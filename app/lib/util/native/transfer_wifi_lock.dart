import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/platform_check.dart';

/// Reference-counted Android Wi-Fi high-performance lock shared across active
/// send and receive sessions so bulk transfers stay at full speed.
class TransferWifiLock {
  static final Set<String> _activeSessions = {};

  static void acquire(String sessionId) {
    if (!checkPlatform([TargetPlatform.android])) {
      return;
    }
    if (_activeSessions.add(sessionId) && _activeSessions.length == 1) {
      unawaited(acquireWifiLockAndroid());
    }
  }

  static void release(String sessionId) {
    if (!checkPlatform([TargetPlatform.android])) {
      return;
    }
    if (_activeSessions.remove(sessionId) && _activeSessions.isEmpty) {
      unawaited(releaseWifiLockAndroid());
    }
  }

  static void releaseAll() {
    if (!checkPlatform([TargetPlatform.android]) || _activeSessions.isEmpty) {
      return;
    }
    _activeSessions.clear();
    unawaited(releaseWifiLockAndroid());
  }
}
