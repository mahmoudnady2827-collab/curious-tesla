import 'dart:async';
import 'dart:convert';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/model/state/server/receive_session_state.dart';
import 'package:localsend_app/model/state/server/receiving_file.dart';
import 'package:localsend_app/pages/home_page.dart';
import 'package:localsend_app/pages/home_page_controller.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/pages/receive_page.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/network/server/server_utils.dart';
import 'package:localsend_app/provider/receive_history_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/selection/selected_receiving_files_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/directories.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/native/transfer_wifi_lock.dart';
import 'package:localsend_app/util/native/tray_helper.dart';
import 'package:localsend_app/widget/dialogs/open_file_dialog.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_status.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/server.dart' show SessionEndReasonV2;
import 'package:localsend_isolates/util/rust.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:logging/logging.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:uuid/uuid.dart';
import 'package:window_manager/window_manager.dart';

final _logger = Logger('ReceiveController');

/// Handles all server events for receiving files.
/// The HTTP requests themselves are served by the Rust server which emits
/// the events handled here.
class ReceiveController {
  final ServerUtils server;
  final Map<String, ReceiveSessionState> _sessions = {};
  final List<HttpServerPrepareUploadEvent> _pendingPrepareQueue = [];
  String? _pendingDecisionSessionId;

  ReceiveController(this.server);

  ReceiveSessionState? getSession(String sessionId) => _sessions[sessionId];

  void clearAllSessions() {
    for (final sessionId in _sessions.keys) {
      TransferNotification.stop(sessionId);
      TransferWifiLock.release(sessionId);
      server.ref.notifier(fileTransferProvider).removeSession(sessionId);
    }
    _sessions.clear();
    _pendingPrepareQueue.clear();
    _pendingDecisionSessionId = null;
  }

  void _updateSession(String sessionId, ReceiveSessionState Function(ReceiveSessionState session) update) {
    final existing = _sessions[sessionId];
    if (existing == null) {
      return;
    }
    final updated = update(existing);
    _sessions[sessionId] = updated;
    server.setState(
      (oldState) => oldState?.copyWith(
        session: oldState.session?.sessionId == sessionId ? updated : oldState.session,
      ),
    );
  }

  void _drainPendingPrepareQueue() {
    if (_pendingDecisionSessionId != null || _pendingPrepareQueue.isEmpty) {
      return;
    }
    final next = _pendingPrepareQueue.removeAt(0);
    unawaited(_handlePrepareUpload(next));
  }

  /// A device registered itself on this server.
  Future<void> onRegister(HttpServerRegisterEvent event) async {
    if (event.info.fingerprint == server.ref.read(securityProvider).certificateHash) {
      // "I talked to myself lol"
      return;
    }

    // Feed the device into the discovery store; it comes back (and is
    // registered) via the [StartDiscoveryListener] stream.
    server.ref.redux(parentIsolateProvider).dispatch(IsolateDiscoveryObserveInboundAction(device: event.info.toDevice(event.ip, withChannel: true)));
    server.ref.notifier(discoveryLoggerProvider).addLog('[DISCOVER/TCP] Received "/register" HTTP request: ${event.info.alias} (${event.ip})');
  }

  /// A sender requests to upload files.
  /// The Rust server allows multiple concurrent v2 upload sessions while keeping
  /// pending approval decisions in FIFO order, so incoming requests arriving
  /// while another request awaits user approval are queued until decided.
  Future<void> onPrepareUpload(HttpServerPrepareUploadEvent event) async {
    if (_pendingDecisionSessionId != null) {
      _pendingPrepareQueue.add(event);
      return;
    }
    await _handlePrepareUpload(event);
  }

  Future<void> _handlePrepareUpload(HttpServerPrepareUploadEvent event) async {
    _pendingDecisionSessionId = event.sessionId;

    final previousSession = server.getStateOrNull()?.session;
    if (previousSession != null && previousSession.status != SessionStatus.sending) {
      // Old session already finished or was waiting/canceled; close it before focusing the new one.
      // Active sending sessions stay alive in [_sessions] so concurrent transfers continue uninterrupted.
      closeSession(previousSession.sessionId);
    }

    final settings = server.ref.read(settingsProvider);
    final destinationDir = settings.destination ?? await getDefaultDestinationDirectory();
    final cacheDir = await getCacheDirectory();
    final sessionId = event.sessionId;
    final files = {
      for (final entry in event.files.entries) entry.key: entry.value.toDart(),
    };

    // Never use the self-reported fingerprint in the JSON payload: the server provides
    // the one proven by the sender's mTLS certificate (or, with encryption disabled, the
    // self-reported one). It is null for an anonymous sender (e.g. a browser on the
    // receive-via-link page), which must never be treated as a favorite.
    final senderFingerprint = event.senderFingerprint;
    final senderFavorite = senderFingerprint == null
        ? null
        : server.ref.read(favoritesProvider).firstWhereOrNull((e) => e.fingerprint == senderFingerprint);

    _logger.info('Session Id: $sessionId');
    _logger.info('Destination Directory: $destinationDir');

    final initialSession = ReceiveSessionState(
      sessionId: sessionId,
      status: SessionStatus.waiting,
      sender: event.info.toDevice(event.ip, withChannel: false).copyWith(fingerprint: senderFingerprint ?? ''),
      senderAlias: senderFavorite?.alias ?? event.info.alias,
      files: {
        for (final file in files.values)
          file.id: ReceivingFile(
            file: file,
            token: null,
            desiredName: null,
            path: null,
            savedToGallery: false,
            errorMessage: null,
          ),
      },
      startTime: null,
      endTime: null,
      destinationDirectory: destinationDir,
      cacheDirectory: cacheDir,
      saveToGallery: checkPlatformWithGallery() && settings.saveToGallery && files.values.every((f) => !f.fileName.contains('/')),
      createdDirectories: {},
    );

    _sessions[sessionId] = initialSession;
    server.setState(
      (oldState) => oldState?.copyWith(
        session: initialSession,
      ),
    );

    server.ref
        .notifier(fileTransferProvider)
        .setStatuses(
          sessionId: sessionId,
          statuses: {for (final file in files.values) file.id: FileStatus.queue},
        );

    bool quickSave = settings.quickSave && !initialSession.isMessageRequest;
    final quickSaveFromFavorites = settings.quickSaveFromFavorites && !initialSession.isMessageRequest;
    if (quickSaveFromFavorites && senderFavorite != null) {
      quickSave = true;
    }
    if (server.getState().webUpload && settings.receiveViaLinkAutoAccept && !initialSession.isMessageRequest) {
      // The upload page (receive via link) is being served and requests should be accepted automatically.
      quickSave = true;
    }

    if (quickSave) {
      // Push before accepting: the permission request in [acceptFileRequest] may block for a while.
      // ignore: use_build_context_synchronously, unawaited_futures
      Routerino.context.pushImmediately(
        () => ProgressPage(
          showAppBar: false,
          closeSessionOnClose: true,
          sessionId: sessionId,
        ),
      );

      // accept all files
      await acceptFileRequest({
        for (final f in files.values) f.id: f.fileName,
      });
      return;
    }

    if (checkPlatformHasTray() && (await windowManager.isMinimized() || !(await windowManager.isVisible()) || !(await windowManager.isFocused()))) {
      await showFromTray();
    }

    final message = initialSession.message;
    if (message != null) {
      // Message already received
      await server.ref
          .redux(receiveHistoryProvider)
          .dispatchAsync(
            AddHistoryEntryAction(
              entryId: const Uuid().v4(),
              fileName: message,
              fileType: FileType.text,
              path: null,
              savedToGallery: false,
              isMessage: true,
              fileSize: utf8.encode(message).length,
              senderAlias: initialSession.senderAlias,
              timestamp: DateTime.now().toUtc(),
            ),
          );
    }

    final receiveProvider = ViewProvider((ref) {
      // No select: comparing the selected session runs the dart_mappable deep equality
      // over the whole files map on every state change.
      final state = ref.watch(serverProvider);
      final session = state?.session?.sessionId == sessionId ? state?.session : ref.notifier(serverProvider).getSession(sessionId);
      return ReceivePageVm(
        status: session?.status,
        sender: session?.sender ?? Device.empty,
        // An anonymous sender (empty fingerprint) has nothing to verify.
        showSenderInfo: session == null || session.sender.fingerprint.isNotEmpty,
        files: session?.files.values.map((f) => f.file).toList() ?? [],
        message: message,
        onAccept: () async {
          if (message != null) {
            // accept nothing
            await ref.notifier(serverProvider).acceptFileRequest({});
            return;
          }

          final selectedFiles = ref.read(selectedReceivingFilesProvider);

          // Push before accepting: the permission request in [acceptFileRequest] may block for a while.
          unawaited(
            Routerino.context.pushAndRemoveUntilImmediately(
              removeUntil: ReceivePage,
              builder: () => ProgressPage(
                showAppBar: false,
                closeSessionOnClose: true,
                sessionId: sessionId,
              ),
            ),
          );

          await ref.notifier(serverProvider).acceptFileRequest(selectedFiles);
        },
        onDecline: () {
          ref.notifier(serverProvider).declineFileRequest();
        },
        onClose: () {
          ref.notifier(serverProvider).closeSession(sessionId);
        },
      );
    });

    server.ref.notifier(selectedReceivingFilesProvider).setFiles(files.values.toList());

    // ignore: use_build_context_synchronously, unawaited_futures
    Routerino.context.push(() => ReceivePage(receiveProvider));
  }

  /// An accepted file started being uploaded.
  /// The server isolate receives and saves the file on its own
  /// ([HttpServerReceiveConfig] was sent with the accept decision);
  /// only the session state is updated here.
  void onFileUpload(HttpServerFileUploadEvent event) {
    final receiveState = _sessions[event.sessionId];
    const allowedStates = {SessionStatus.sending, SessionStatus.finishedWithErrors};
    if (receiveState == null || !allowedStates.contains(receiveState.status)) {
      _logger.warning('Failing upload of file ${event.fileId}: no matching active session');
      // Fail the upload (and any further ones) by cancelling the session on the Rust side.
      server.ref.redux(parentIsolateProvider).dispatch(IsolateHttpServerCancelSessionAction(sessionId: event.sessionId));
      return;
    }

    final fileId = event.fileId;
    final receivingFile = receiveState.files[fileId];
    if (receivingFile == null || receivingFile.desiredName == null) {
      _logger.warning('Unexpected fileId: $fileId');
      server.ref.redux(parentIsolateProvider).dispatch(IsolateHttpServerCancelSessionAction(sessionId: event.sessionId));
      return;
    }

    // begin of actual file transfer
    server.ref.notifier(fileTransferProvider).setStatus(sessionId: event.sessionId, fileId: fileId, status: FileStatus.sending);
    if (receiveState.startTime == null || receiveState.status != SessionStatus.sending) {
      _updateSession(
        event.sessionId,
        (s) => s.copyWith(
          startTime: s.startTime ?? DateTime.now().millisecondsSinceEpoch,
          status: SessionStatus.sending, // in case it was finishedWithErrors and user retries a failed file
        ),
      );
    }
  }

  /// The receive progress of a file reported by the server isolate.
  void onFileUploadProgress(HttpServerFileUploadProgressEvent event) {
    final receiveState = _sessions[event.sessionId];
    if (receiveState == null) {
      return;
    }

    server.ref
        .notifier(fileTransferProvider)
        .setProgress(
          sessionId: event.sessionId,
          fileId: event.fileId,
          progress: event.progress,
        );

    _updateForegroundServiceProgress(receiveState);
  }

  /// Reports the total session progress to the foreground service notification,
  /// so that it stays up to date while the app is minimized.
  void _updateForegroundServiceProgress(ReceiveSessionState session) {
    if (!TransferNotification.shouldUpdate) {
      // Checked before the sum below because progress events arrive several times per second per file.
      return;
    }

    final transferNotifier = server.ref.read(fileTransferProvider);
    int currentBytes = 0;
    int totalBytes = 0;
    for (final receivingFile in session.files.values) {
      if (receivingFile.desiredName == null) {
        // not accepted by the user
        continue;
      }
      final size = receivingFile.file.size;
      totalBytes += size;
      currentBytes += (transferNotifier.getProgress(sessionId: session.sessionId, fileId: receivingFile.file.id) * size).round();
    }

    TransferNotification.update(
      sessionId: session.sessionId,
      currentBytes: currentBytes,
      totalBytes: totalBytes,
      startTime: session.startTime,
      endTime: session.endTime,
    );
  }

  /// A file has been received completely (or failed) by the server isolate.
  Future<void> onFileUploadResult(HttpServerFileUploadResultEvent event) async {
    final receiveState = _sessions[event.sessionId];
    const allowedStates = {SessionStatus.sending, SessionStatus.finishedWithErrors};
    if (receiveState == null || !allowedStates.contains(receiveState.status)) {
      return;
    }

    final fileId = event.fileId;
    final receivingFile = receiveState.files[fileId];
    if (receivingFile == null || receivingFile.desiredName == null) {
      _logger.warning('Unexpected fileId: $fileId');
      return;
    }

    final fileType = receivingFile.file.fileType;
    final filePath = event.path;
    final error = event.error;

    if (error == null) {
      server.ref.notifier(fileTransferProvider).setStatus(sessionId: event.sessionId, fileId: fileId, status: FileStatus.finished);
      _updateSession(
        event.sessionId,
        (s) => s.fileFinished(
          fileId: fileId,
          path: filePath,
          savedToGallery: event.savedToGallery,
          errorMessage: null,
        ),
      );

      // Track it in history
      await server.ref
          .redux(receiveHistoryProvider)
          .dispatchAsync(
            AddHistoryEntryAction(
              entryId: fileId,
              fileName: receivingFile.desiredName!,
              fileType: fileType,
              path: filePath,
              savedToGallery: event.savedToGallery,
              isMessage: false,
              fileSize: receivingFile.file.size,
              senderAlias: receiveState.senderAlias,
              timestamp: DateTime.now().toUtc(),
            ),
          );
    } else {
      server.ref.notifier(fileTransferProvider).setStatus(sessionId: event.sessionId, fileId: fileId, status: FileStatus.failed);
      _updateSession(
        event.sessionId,
        (s) => s.fileFinished(
          fileId: fileId,
          path: null,
          savedToGallery: false,
          errorMessage: error,
        ),
      );
    }

    server.ref
        .notifier(fileTransferProvider)
        .setProgress(
          sessionId: receiveState.sessionId,
          fileId: fileId,
          progress: 1,
        );

    final session = _sessions[event.sessionId];
    if (session == null) {
      return;
    }

    _updateForegroundServiceProgress(session);

    final statuses = server.ref.read(fileTransferProvider).getStatuses(session.sessionId);
    if (allowedStates.contains(session.status) && statuses.isFinishedOrError) {
      // The transfer is over, the process no longer needs to be kept alive for it.
      TransferNotification.stop(session.sessionId);
      TransferWifiLock.release(session.sessionId);

      final hasError = statuses.any((status) => status == FileStatus.failed);
      _updateSession(
        session.sessionId,
        (s) => s.copyWith(
          status: hasError ? SessionStatus.finishedWithErrors : SessionStatus.finished,
          endTime: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      final settings = server.ref.read(settingsProvider);
      // Only auto-close fully successful sessions: a failed file may still be
      // retried by the sender (e.g. after a checksum mismatch), which requires
      // the session to stay open.
      bool quickSave = settings.quickSave && !hasError && !session.isMessageRequest;
      final quickSaveFromFavorites = settings.quickSaveFromFavorites && !hasError && !session.isMessageRequest;
      if (quickSaveFromFavorites && session.sender.fingerprint.isNotEmpty) {
        final bool isFavorite = server.ref.read(favoritesProvider).any((e) => e.fingerprint == session.sender.fingerprint);
        if (isFavorite) {
          quickSave = true;
        }
      }
      if (quickSave) {
        // close the session **after** the response has been sent
        Future.delayed(Duration.zero, () {
          final wasFocused = server.getStateOrNull()?.session?.sessionId == session.sessionId;
          closeSession(session.sessionId);
          _logger.info('Closing session');

          if (wasFocused) {
            // ignore: use_build_context_synchronously, discarded_futures
            Routerino.context.pushRootImmediately(() => const HomePage(initialTab: HomeTab.receive, appStart: false));

            // open the dialog to open file instantly
            if (filePath != null && filePath.isNotEmpty) {
              // ignore: discarded_futures
              OpenFileDialog.open(
                Routerino.context, // ignore: use_build_context_synchronously
                filePath: filePath,
                fileType: fileType,
                openGallery: event.savedToGallery,
              );
            }
          }
        });
      }
      _logger.info('Received all files.');
    }
  }

  /// An upload session ended on the Rust server.
  void onSessionEnd(HttpServerSessionEndEvent event) {
    final receiveSession = _sessions[event.sessionId];
    if (receiveSession == null) {
      return;
    }

    switch (event.reason) {
      case SessionEndReasonV2.finished:
        // Already handled when the last file finished.
        break;
      case SessionEndReasonV2.cancelled:
        _cancelBySender(event.sessionId);
    }
  }

  /// The sender aborted the request while the user was still deciding.
  void onPrepareUploadAborted(HttpServerPrepareUploadAbortedEvent event) {
    final queuedIndex = _pendingPrepareQueue.indexWhere((e) => e.sessionId == event.sessionId);
    if (queuedIndex != -1) {
      _pendingPrepareQueue.removeAt(queuedIndex);
      return;
    }

    final receiveSession = _sessions[event.sessionId];
    if (receiveSession == null || receiveSession.status != SessionStatus.waiting) {
      return;
    }

    if (_pendingDecisionSessionId == event.sessionId) {
      _pendingDecisionSessionId = null;
    }
    _cancelBySender(event.sessionId);
    _drainPendingPrepareQueue();
  }

  /// A remote device cancels a transfer this application is currently
  /// *sending* to it.
  void onCancelReceived(HttpServerCancelReceivedEvent event) {
    final sendSessions = server.ref.read(sendProvider);
    final selectedSession = sendSessions.values.firstWhereOrNull((s) => s.remoteSessionId == event.sessionId);
    if (selectedSession == null) {
      return;
    }

    if (selectedSession.target.ip != event.ip) {
      return;
    }

    if (selectedSession.status != SessionStatus.sending) {
      return;
    }

    server.ref
        .notifier(sendProvider)
        .cancelSessionByReceiver(
          selectedSession.sessionId,
        );
  }

  /// Another application instance requested the running application to show itself.
  /// The show token has already been checked by the Rust server.
  void onShow(HttpServerShowEvent event) {
    if (!checkPlatformIsDesktop()) {
      return;
    }

    // ignore: discarded_futures
    showFromTray().catchError((e) {
      // don't wait for it
      _logger.severe('Failed to show from tray', e);
    });

    final args = event.args;
    if (args.isEmpty) {
      return;
    }

    // ignore: unawaited_futures, discarded_futures
    server.ref.redux(selectedSendingFilesProvider).dispatchAsyncTakeResult(LoadSelectionFromArgsAction(args)).then((filesAdded) {
      if (filesAdded) {
        server.ref.redux(homePageControllerProvider).dispatch(ChangeTabAction(HomeTab.send));
      }
    });
  }

  /// Accepts the file request with the given [fileNameMap] (file id -> desired file name).
  Future<void> acceptFileRequest(Map<String, String> fileNameMap) async {
    final targetId = _pendingDecisionSessionId ?? server.getStateOrNull()?.session?.sessionId;
    final session = targetId != null ? _sessions[targetId] : null;
    if (session == null || session.status != SessionStatus.waiting) {
      return;
    }

    if (fileNameMap.isEmpty) {
      // nothing selected, the Rust server responds with 204 and creates no session
      // This usually happens for message transfers
      server.ref.redux(parentIsolateProvider).dispatch(IsolateHttpServerPrepareUploadDecisionAction(config: _buildReceiveConfig(session, {})));
      if (_pendingDecisionSessionId == session.sessionId) {
        _pendingDecisionSessionId = null;
      }
      closeSession(session.sessionId);
      _drainPendingPrepareQueue();
      return;
    }

    _updateSession(
      session.sessionId,
      (receiveState) => receiveState.copyWith(
        status: SessionStatus.sending,
        files: Map.fromEntries(
          receiveState.files.values.map((entry) {
            final desiredName = fileNameMap[entry.file.id];
            return MapEntry(
              entry.file.id,
              ReceivingFile(
                file: entry.file,
                token: null,
                desiredName: desiredName,
                path: null,
                savedToGallery: false,
                errorMessage: null,
              ),
            );
          }),
        ),
      ),
    );

    server.ref
        .notifier(fileTransferProvider)
        .setStatuses(
          sessionId: session.sessionId,
          statuses: {
            for (final file in session.files.values) file.file.id: fileNameMap.containsKey(file.file.id) ? FileStatus.queue : FileStatus.skipped,
          },
        );

    // The storage permission only exists below Android 13 (scoped storage): newer versions
    // auto-deny the request, but the round trip through the system permission activity
    // still blocks the UI noticeably.
    final androidSdkInt = server.ref.read(deviceInfoProvider).androidSdkInt;
    if (checkPlatform([TargetPlatform.android]) && androidSdkInt != null && androidSdkInt < 33) {
      try {
        final result = await Permission.storage.request();
        _logger.info('storage permission: $result');
      } catch (e) {
        _logger.warning('Could not request storage permission', e);
      }
    }

    if (_pendingDecisionSessionId != session.sessionId) {
      // The pending prepare-upload request was aborted while waiting for permission;
      // Rust already removed it from pending_decisions.
      _drainPendingPrepareQueue();
      return;
    }

    final updatedSession = _sessions[session.sessionId];
    if (updatedSession == null) {
      _pendingDecisionSessionId = null;
      _drainPendingPrepareQueue();
      return;
    }

    // Keep the process alive and Wi-Fi at full performance for the whole transfer.
    // Started here because the app is still in the foreground (Android 12+ rejects
    // starting a foreground service from the background) and after storage permission.
    TransferNotification.start(sessionId: session.sessionId, receiving: true);
    TransferWifiLock.acquire(session.sessionId);

    // From here on, the server isolate receives all accepted files on its own
    // and reports back via upload progress/result events.
    server.ref
        .redux(parentIsolateProvider)
        .dispatch(IsolateHttpServerPrepareUploadDecisionAction(config: _buildReceiveConfig(updatedSession, fileNameMap)));
    _pendingDecisionSessionId = null;
    _drainPendingPrepareQueue();
  }

  HttpServerReceiveConfig _buildReceiveConfig(ReceiveSessionState session, Map<String, String> fileNameMap) {
    return HttpServerReceiveConfig(
      sessionId: session.sessionId,
      fileNameMap: fileNameMap,
      destinationDirectory: session.destinationDirectory,
      cacheDirectory: session.cacheDirectory,
      saveToGallery: session.saveToGallery,
      androidSdkInt: server.ref.read(deviceInfoProvider).androidSdkInt,
    );
  }

  void declineFileRequest() {
    final targetId = _pendingDecisionSessionId ?? server.getStateOrNull()?.session?.sessionId;
    final session = targetId != null ? _sessions[targetId] : null;
    if (session == null || session.status != SessionStatus.waiting) {
      return;
    }

    server.ref.redux(parentIsolateProvider).dispatch(IsolateHttpServerPrepareUploadDecisionAction(config: null));
    if (_pendingDecisionSessionId == session.sessionId) {
      _pendingDecisionSessionId = null;
    }
    closeSession(session.sessionId);
    _drainPendingPrepareQueue();
  }

  /// Updates the destination directory for the current session.
  void setSessionDestinationDir(String destinationDirectory) {
    final sessionId = server.getStateOrNull()?.session?.sessionId;
    if (sessionId == null) {
      return;
    }
    _updateSession(
      sessionId,
      (s) => s.copyWith(destinationDirectory: destinationDirectory.replaceAll('\\', '/')),
    );
  }

  /// Updates the "saveToGallery" setting for the current session.
  void setSessionSaveToGallery(bool saveToGallery) {
    final sessionId = server.getStateOrNull()?.session?.sessionId;
    if (sessionId == null) {
      return;
    }
    _updateSession(
      sessionId,
      (s) => s.copyWith(saveToGallery: saveToGallery),
    );
  }

  /// In addition to [closeSession], this method also
  /// - cancels the session on the Rust server so that further uploads fail
  /// - notifies the sender that the session has been canceled
  void cancelSession([String? sessionId]) async {
    final targetId = sessionId ?? server.getStateOrNull()?.session?.sessionId;
    final session = targetId != null ? _sessions[targetId] : null;
    if (session == null) {
      // the server is not running or session already closed
      return;
    }

    // fail further uploads
    server.ref.redux(parentIsolateProvider).dispatch(IsolateHttpServerCancelSessionAction(sessionId: session.sessionId));

    // notify sender
    final target = session.sender;
    try {
      server.ref
          .read(httpProvider)
          .pinnedTo(target.fingerprint)
          // ignore: unawaited_futures
          .cancel(
            protocol: target.getProtocolType(),
            ip: target.ip!,
            port: target.port,
            sessionId: session.sessionId,
          );
    } catch (e) {
      _logger.warning('Failed to notify sender', e);
    }

    closeSession(session.sessionId);
  }

  void closeSession([String? sessionId]) {
    final targetId = sessionId ?? server.getStateOrNull()?.session?.sessionId;
    if (targetId == null) {
      return;
    }

    TransferNotification.stop(targetId);
    TransferWifiLock.release(targetId);
    _sessions.remove(targetId);

    server.setState(
      (oldState) => oldState?.copyWith(
        session: oldState.session?.sessionId == targetId ? null : oldState.session,
      ),
    );
    server.ref.notifier(fileTransferProvider).removeSession(targetId);
  }

  void _cancelBySender(String sessionId) {
    final receiveSession = _sessions[sessionId];
    if (receiveSession == null) {
      return;
    }

    TransferNotification.stop(sessionId);
    TransferWifiLock.release(sessionId);

    if (receiveSession.status == SessionStatus.waiting && server.getStateOrNull()?.session?.sessionId == sessionId) {
      // received cancel during accept/decline
      // pop just in case if user is in [ReceiveOptionsPage]
      Routerino.context.popUntil(ReceivePage);
    }

    _updateSession(
      sessionId,
      (s) => s.copyWith(
        status: SessionStatus.canceledBySender,
        endTime: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }
}

extension on ReceiveSessionState {
  ReceiveSessionState fileFinished({
    required String fileId,
    required String? path,
    required bool savedToGallery,
    required String? errorMessage,
  }) {
    return copyWith(
      files: {...files}
        ..update(
          fileId,
          (file) => file.copyWith(
            path: path,
            savedToGallery: savedToGallery,
            errorMessage: errorMessage,
          ),
        ),
    );
  }
}
