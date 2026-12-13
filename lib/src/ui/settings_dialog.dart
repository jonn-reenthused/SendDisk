import 'package:material_ui/material_ui.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';

import '../settings.dart';

/// Settings dialog — Com Port / Baud Rate / High Speed / Verbose
/// (mirrors the original's File > Settings dialog).
class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key, required this.settings});

  final AppSettings settings;

  static Future<void> show(BuildContext context, AppSettings settings) {
    return showDialog(
      context: context,
      builder: (_) => SettingsDialog(settings: settings),
    );
  }

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  List<String> _ports = [];

  @override
  void initState() {
    super.initState();
    _refreshPorts();
  }

  void _refreshPorts() {
    setState(() {
      _ports = SerialPort.availablePorts;
      _ports.sort();
    });
  }

  String _portLabel(String name) {
    final port = SerialPort(name);
    try {
      final desc = port.description;
      var label = name;
      if (desc != null && desc.isNotEmpty && desc != name) {
        label = '$name — $desc';
      }
      return label;
    } finally {
      port.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final portValue = _ports.contains(s.port)
        ? s.port
        : (_ports.isNotEmpty ? _ports.first : '');

    return AlertDialog(
      title: const Text('Settings'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(width: 90, child: Text('Com Port')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: portValue.isEmpty ? null : portValue,
                    isExpanded: true,
                    items: [
                      for (final p in _ports)
                        DropdownMenuItem(value: p, child: Text(_portLabel(p))),
                    ],
                    onChanged: (v) => s.port = v ?? '',
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh),
                  tooltip: 'Refresh port list',
                  onPressed: _refreshPorts,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const SizedBox(width: 90, child: Text('Baud Rate')),
                DropdownButton<int>(
                  value: s.baud,
                  items: const [
                    DropdownMenuItem(value: 9600, child: Text('9600 bps')),
                    DropdownMenuItem(value: 19200, child: Text('19200 bps')),
                  ],
                  onChanged: (v) => setState(() => s.baud = v ?? 9600),
                ),
              ],
            ),
            CheckboxListTile(
              title: const Text('High Speed'),
              subtitle: const Text(
                  'Receive from the 88 at 38400 bps (19200 bps, capable models only)'),
              value: s.highSpeed,
              onChanged: (v) => setState(() => s.highSpeed = v ?? false),
            ),
            CheckboxListTile(
              title: const Text('Verbose'),
              subtitle: const Text('Log per-track/sector detail'),
              value: s.verbose,
              onChanged: (v) => setState(() => s.verbose = v ?? false),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('OK'),
        ),
      ],
    );
  }
}
