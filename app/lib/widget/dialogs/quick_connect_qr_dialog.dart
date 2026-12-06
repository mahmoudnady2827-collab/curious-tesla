import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/provider/local_ip_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/ip_helper.dart';
import 'package:localsend_app/util/quick_connect.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// Displays a scannable Quick Connect QR code encoding this device's IPs, port,
/// protocol, and certificate fingerprint for instant pairing without waiting on
/// multicast discovery.
class QuickConnectQrDialog extends StatefulWidget {
  const QuickConnectQrDialog({super.key});

  @override
  State<QuickConnectQrDialog> createState() => _QuickConnectQrDialogState();
}

class _QuickConnectQrDialogState extends State<QuickConnectQrDialog> with Refena {
  String? _selectedIp;

  @override
  Widget build(BuildContext context) {
    final serverState = ref.watch(serverProvider);
    final settings = ref.watch(settingsProvider);
    final localIps = ref.watch(localIpProvider.select((s) => s.localIps));
    final fingerprint = ref.watch(securityProvider.select((s) => s.certificateHash));

    final alias = serverState?.alias ?? settings.alias;
    final port = serverState?.port ?? settings.port;
    final https = serverState?.https ?? settings.https;
    final activeIp = (_selectedIp != null && localIps.contains(_selectedIp))
        ? _selectedIp
        : pickPrimaryLocalIp(localIps);

    final quickUri = buildQuickConnectUri(
      localIps: localIps,
      port: port,
      https: https,
      fingerprint: fingerprint,
      alias: alias,
      preferredIp: activeIp,
    );

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.qr_code_2),
          SizedBox(width: 8),
          Flexible(child: Text('Quick Connect QR')),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (localIps.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text(
                  'No active local network IP detected. Connect to Wi-Fi or Hotspot first.',
                  textAlign: TextAlign.center,
                ),
              )
            else ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SizedBox(
                  width: 210,
                  height: 210,
                  child: PrettyQrView.data(
                    errorCorrectLevel: QrErrorCorrectLevel.M,
                    data: quickUri,
                    decoration: const PrettyQrDecoration(
                      shape: PrettyQrSmoothSymbol(
                        roundFactor: 0.2,
                        color: Colors.black,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                alias,
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 4),
              if (activeIp != null)
                SelectableText(
                  '#${activeIp.visualId}  •  $activeIp:$port (${https ? 'HTTPS' : 'HTTP'})',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              if (localIps.length > 1) ...[
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  key: ValueKey(activeIp),
                  initialValue: activeIp,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Network Interface IP',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  items: localIps
                      .map(
                        (ip) => DropdownMenuItem(
                          value: ip,
                          child: Text('$ip (#${ip.visualId})', overflow: TextOverflow.ellipsis),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    setState(() => _selectedIp = value);
                  },
                ),
              ],
              const SizedBox(height: 10),
              Text(
                'Scan with another device camera or copy the link into LocalSend for instant pairing.',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.grey),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (localIps.isNotEmpty)
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: quickUri));
              if (context.mounted) {
                context.showSnackBar(t.general.copiedToClipboard);
              }
            },
            icon: const Icon(Icons.copy, size: 18),
            label: Text(t.general.copy),
          ),
        FilledButton(
          onPressed: () => context.pop(),
          child: Text(t.general.close),
        ),
      ],
    );
  }
}
