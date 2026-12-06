import 'dart:async';

import 'package:collection/collection.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/last_devices.provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart';
import 'package:localsend_isolates/util/rust.dart';
import 'package:refena_flutter/refena_flutter.dart';

class ParsedQuickConnectTarget {
  final List<String> candidateIps;
  final int? port;
  final bool? https;
  final String? fingerprint;
  final String? alias;

  const ParsedQuickConnectTarget({
    required this.candidateIps,
    this.port,
    this.https,
    this.fingerprint,
    this.alias,
  });
}

/// Builds a `localsend://connect?...` URI suitable for QR codes and instant pairing.
String buildQuickConnectUri({
  required List<String> localIps,
  required int port,
  required bool https,
  required String fingerprint,
  required String alias,
  String? preferredIp,
}) {
  final orderedIps = <String>[
    if (preferredIp != null && preferredIp.isNotEmpty) preferredIp,
    ...localIps.where((ip) => ip != preferredIp),
  ];
  final query = <String, String>{
    if (orderedIps.isNotEmpty) 'ip': orderedIps.first,
    if (orderedIps.length > 1) 'ips': orderedIps.join(','),
    'port': port.toString(),
    'https': https ? '1' : '0',
    if (fingerprint.isNotEmpty) 'fp': fingerprint,
    if (alias.isNotEmpty) 'alias': alias,
  };
  return Uri(
    scheme: 'localsend',
    host: 'connect',
    queryParameters: query,
  ).toString();
}

/// Parses a `localsend://connect?...` URI, `http(s)://ip:port`, `ip:port`, `ip`,
/// or `#123` / `123` hashtag suffix into candidate connection endpoints.
ParsedQuickConnectTarget? parseQuickConnectInput(
  String rawInput, {
  required List<String> localIps,
}) {
  final input = rawInput.trim();
  if (input.isEmpty) {
    return null;
  }

  // 1. Deep link / QR payload: localsend://connect?ip=...&ips=...&port=...
  if (input.startsWith('localsend://')) {
    final uri = Uri.tryParse(input);
    if (uri == null || uri.host != 'connect') {
      return null;
    }
    final ips = <String>[];
    final primaryIp = uri.queryParameters['ip']?.trim();
    if (primaryIp != null && primaryIp.isNotEmpty) {
      ips.add(primaryIp);
    }
    final extraIps = uri.queryParameters['ips'];
    if (extraIps != null && extraIps.isNotEmpty) {
      for (final ip in extraIps.split(',')) {
        final trimmed = ip.trim();
        if (trimmed.isNotEmpty && !ips.contains(trimmed)) {
          ips.add(trimmed);
        }
      }
    }
    if (ips.isEmpty) {
      return null;
    }
    final port = int.tryParse(uri.queryParameters['port'] ?? '');
    final httpsParam = uri.queryParameters['https'];
    final bool? https = switch (httpsParam) {
      '1' || 'true' => true,
      '0' || 'false' => false,
      _ => null,
    };
    return ParsedQuickConnectTarget(
      candidateIps: ips,
      port: port,
      https: https,
      fingerprint: uri.queryParameters['fp'],
      alias: uri.queryParameters['alias'],
    );
  }

  // 2. HTTP / HTTPS URL (e.g. WebShare QR or copied URL)
  if (input.startsWith('http://') || input.startsWith('https://')) {
    final uri = Uri.tryParse(input);
    if (uri != null && uri.host.isNotEmpty) {
      return ParsedQuickConnectTarget(
        candidateIps: [uri.host],
        port: uri.hasPort ? uri.port : null,
        https: uri.scheme == 'https',
      );
    }
  }

  // 3. Hashtag suffix (#123 or 123)
  final strippedHash = input.startsWith('#') ? input.substring(1).trim() : input;
  final octet = int.tryParse(strippedHash);
  if (octet != null && octet >= 0 && octet <= 255) {
    final prefixes = localIps
        .where((ip) => !ip.contains(':'))
        .map((ip) => ip.split('.').take(3).join('.'))
        .where((prefix) => prefix.isNotEmpty)
        .toSet()
        .toList();
    return ParsedQuickConnectTarget(
      candidateIps: prefixes.map((prefix) => '$prefix.$octet').toList(),
    );
  }

  // 4. Bracketed IPv6 with optional port: [fe80::1]:53317
  if (input.startsWith('[')) {
    final endBracket = input.indexOf(']');
    if (endBracket > 1) {
      final hostPart = input.substring(1, endBracket).trim();
      final rest = input.substring(endBracket + 1).trim();
      int? portPart;
      if (rest.startsWith(':')) {
        portPart = int.tryParse(rest.substring(1).trim());
      }
      if (hostPart.isNotEmpty && (rest.isEmpty || (portPart != null && portPart > 0 && portPart <= 65535))) {
        return ParsedQuickConnectTarget(
          candidateIps: [hostPart],
          port: portPart,
        );
      }
    }
  }

  // 5. IPv4:port
  final lastColon = input.lastIndexOf(':');
  if (lastColon > 0 && !input.contains('[')) {
    final hostPart = input.substring(0, lastColon).trim();
    final portPart = int.tryParse(input.substring(lastColon + 1).trim());
    if (hostPart.isNotEmpty && portPart != null && portPart > 0 && portPart <= 65535 && !hostPart.contains(':')) {
      return ParsedQuickConnectTarget(
        candidateIps: [hostPart],
        port: portPart,
      );
    }
  }

  // 5. Raw IP / hostname
  return ParsedQuickConnectTarget(candidateIps: [input]);
}

/// Probes candidate IPs in parallel (trying the requested protocol first and
/// falling back to the opposite HTTP/HTTPS mode if needed) and registers the
/// discovered peer in [nearbyDevicesProvider] and [lastDevicesProvider].
Future<Device> connectToQuickTarget({
  required Ref ref,
  required ParsedQuickConnectTarget target,
  required int defaultPort,
  required bool defaultHttps,
}) async {
  final port = target.port ?? defaultPort;
  final preferredHttps = target.https ?? defaultHttps;
  final protocolsToTry = target.https != null
      ? <bool>[preferredHttps]
      : <bool>[preferredHttps, !preferredHttps];

  final payload = ref.read(deviceFullInfoProvider).toRegisterDto();
  final completer = Completer<Device>();
  Object? lastError;

  final futures = <Future<void>>[];
  for (final https in protocolsToTry) {
    for (final ip in target.candidateIps) {
      futures.add(() async {
        try {
          final response = await ref
              .read(httpProvider)
              .discovery
              .register(
                protocol: https ? ProtocolType.https : ProtocolType.http,
                ip: ip,
                port: port,
                payload: payload,
              );
          final device = response.body.toDevice(ip, port, https);
          if (target.fingerprint != null &&
              target.fingerprint!.isNotEmpty &&
              device.fingerprint.toUpperCase() != target.fingerprint!.toUpperCase()) {
            throw StateError('Device fingerprint mismatch');
          }
          if (!completer.isCompleted) {
            completer.complete(device);
          }
        } catch (e) {
          lastError = e;
        }
      }());
    }
  }

  try {
    final device = await Future.any<Device?>([
      completer.future,
      Future.wait(futures).then((_) => completer.isCompleted ? completer.future : null),
    ]);
    if (device == null) {
      throw lastError ?? StateError('No device responded');
    }
    ref.redux(lastDevicesProvider).dispatch(AddLastDeviceAction(device));
    await ref.redux(nearbyDevicesProvider).dispatchAsync(RegisterDeviceAction(device));
    ref.redux(parentIsolateProvider).dispatch(IsolateDiscoveryObserveInboundAction(device: device));
    return device;
  } catch (e) {
    final error = lastError;
    if (error != null) {
      throw error;
    }
    rethrow;
  }
}

/// Convenience helper for handling a scanned or pasted URI string directly.
Future<Device?> tryConnectFromRawInput({
  required Ref ref,
  required String rawInput,
  required List<String> localIps,
  required int defaultPort,
  required bool defaultHttps,
}) async {
  final parsed = parseQuickConnectInput(rawInput, localIps: localIps);
  if (parsed == null || parsed.candidateIps.isEmpty) {
    return null;
  }
  return connectToQuickTarget(
    ref: ref,
    target: parsed,
    defaultPort: defaultPort,
    defaultHttps: defaultHttps,
  );
}

String? pickPrimaryLocalIp(List<String> localIps) {
  return localIps.firstWhereOrNull((ip) => !ip.contains(':')) ?? localIps.firstOrNull;
}
