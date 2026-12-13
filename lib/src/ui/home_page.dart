import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../protocol/d88.dart';
import '../settings.dart';
import '../worker/transfer_worker.dart';
import 'image_manager.dart';
import 'settings_dialog.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _settings = AppSettings();
  TransferWorker? _worker;

  final _outputFolderCtrl = TextEditingController();
  final _fileNameCtrl = TextEditingController();
  final _diskTitleCtrl = TextEditingController();
  final _logCtrl = ScrollController();

  final List<String> _log = [];
  double? _progress;
  bool _busy = false;
  String _status = 'Ready';

  // send-mode image list
  Uint8List? _sendFileBytes;
  List<D88ImageInfo> _images = [];
  int _selectedImage = 0;

  static const _modes = [
    (JobType.loader88, 'PC-88 Transmit Loader', 'Send XDISK2.BAS to the PC-88'),
    (JobType.romReceive, 'ROM Receive File', 'Dump ROM images from the PC-88'),
    (
      JobType.diskReceive,
      'Receive Disk Image',
      'Read a disk into a .D88 image'
    ),
    (JobType.diskSend, 'Send Disk Image', 'Write a .D88 image to disk'),
    (
      JobType.loader80,
      'PC-80 Transmit Loader',
      'Send RSLOAD.BAS to the PC-8001mkII/SR'
    ),
  ];

  JobType get _mode => _modes[_settings.mode].$1;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final s = await AppSettings.load();
    s.port = s.port;
    setState(() {
      _settings
        ..port = s.port
        ..baud = s.baud
        ..highSpeed = s.highSpeed
        ..verbose = s.verbose
        ..mode = s.mode
        ..outputFolder = s.outputFolder
        ..fileName = s.fileName
        ..diskTitle = s.diskTitle
        ..protect = s.protect
        ..drive = s.drive
        ..media = s.media;
      _outputFolderCtrl.text = s.outputFolder;
      _fileNameCtrl.text = s.fileName;
      _diskTitleCtrl.text = s.diskTitle;
      if (s.fileName.isNotEmpty && _mode == JobType.diskSend) {
        _loadSendFile(s.fileName);
      }
    });
    _worker = await TransferWorker.spawn();
    _worker!.onEvent = _onWorkerEvent;
  }

  @override
  void dispose() {
    _worker?.dispose();
    _outputFolderCtrl.dispose();
    _fileNameCtrl.dispose();
    _diskTitleCtrl.dispose();
    _logCtrl.dispose();
    super.dispose();
  }

  void _save() {
    _settings
      ..outputFolder = _outputFolderCtrl.text
      ..fileName = _fileNameCtrl.text
      ..diskTitle = _diskTitleCtrl.text;
    _settings.save();
  }

  // -- worker events -------------------------------------------------------

  void _onWorkerEvent(Map<String, dynamic> e) {
    switch (e['type']) {
      case 'log':
        _appendLog(e['text'] as String);
        break;
      case 'progress':
        setState(() {
          _progress = (e['total'] as int) > 0
              ? (e['done'] as int) / (e['total'] as int)
              : null;
        });
        break;
      case 'prompt':
        _showPrompt(e['text'] as String);
        break;
      case 'done':
        setState(() {
          _busy = false;
          _progress = null;
          _status = e['detail'] as String? ?? 'Done';
        });
        _appendLog(_status);
        break;
      case 'error':
        setState(() {
          _busy = false;
          _progress = null;
          _status = 'Error: ${e['message']}';
        });
        _appendLog(_status);
        break;
    }
  }

  void _appendLog(String text) {
    setState(() {
      _log.add(text);
      if (_log.length > 2000) _log.removeRange(0, 500);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logCtrl.hasClients) {
        _logCtrl.jumpTo(_logCtrl.position.maxScrollExtent);
      }
    });
  }

  Future<void> _showPrompt(String text) async {
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Please confirm'),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    _worker?.answerPrompt(go ?? false);
  }

  // -- file pickers ---------------------------------------------------------

  Future<void> _pickOutputFolder() async {
    final dir = await FilePicker.pickDirectory(
      dialogTitle: 'Output Folder',
      initialDirectory:
          _outputFolderCtrl.text.isEmpty ? null : _outputFolderCtrl.text,
    );
    if (dir != null) {
      _outputFolderCtrl.text = dir.toFilePath();
      _save();
    }
  }

  Future<void> _pickSendFile() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'Enter image file name',
      type: FileType.custom,
      allowedExtensions: ['d88', 'D88'],
      initialDirectory:
          _outputFolderCtrl.text.isEmpty ? null : _outputFolderCtrl.text,
    );
    final path = files.isEmpty ? null : files.single.path;
    if (path != null) {
      _fileNameCtrl.text = path;
      _loadSendFile(path);
      _save();
    }
  }

  void _loadSendFile(String path) {
    try {
      _sendFileBytes = File(path).readAsBytesSync();
      _images = D88Image.listImages(_sendFileBytes!);
      _selectedImage = _images.isEmpty ? -1 : 0;
      setState(() {});
    } catch (e) {
      _sendFileBytes = null;
      _images = [];
      _appendLog('Unable to open specified file: $e');
    }
  }

  // -- run ------------------------------------------------------------------

  Future<void> _run() async {
    if (_busy) return;
    _save();
    final s = _settings;

    if (s.port.isEmpty) {
      _appendLog('Please select a communication port in Settings.');
      return;
    }

    final job = <String, dynamic>{
      'type': _mode.index,
      'device': s.port,
      'baud': s.baud,
      'highSpeed': s.highSpeed,
      'verbose': s.verbose,
      'drive': s.drive,
      'media': s.media,
    };

    try {
      switch (_mode) {
        case JobType.loader88:
          job['payload'] = (await rootBundle.load('assets/xdisk2.bas'))
              .buffer
              .asUint8List();
          break;
        case JobType.loader80:
          job['payload'] = (await rootBundle.load('assets/rsload.bas'))
              .buffer
              .asUint8List();
          break;
        case JobType.romReceive:
          if (_outputFolderCtrl.text.isEmpty) {
            _appendLog('Invalid folder specification');
            return;
          }
          job['outputPath'] = _outputFolderCtrl.text;
          break;
        case JobType.diskReceive:
          if (_outputFolderCtrl.text.isEmpty) {
            _appendLog('Invalid folder specification');
            return;
          }
          if (_fileNameCtrl.text.isEmpty) {
            _appendLog('Must select a file to write to or from');
            return;
          }
          var path = _fileNameCtrl.text;
          if (!path.contains('/') && !path.contains('\\')) {
            path = '${_outputFolderCtrl.text}/$path';
          }
          if (!path.toLowerCase().endsWith('.d88')) path += '.d88';
          job['outputPath'] = path;
          job['diskTitle'] = _diskTitleCtrl.text;
          job['writeProtect'] = s.protect;
          break;
        case JobType.diskSend:
          if (_sendFileBytes == null) {
            if (_fileNameCtrl.text.isNotEmpty) _loadSendFile(_fileNameCtrl.text);
            if (_sendFileBytes == null) {
              _appendLog('Must select a file to write to or from');
              return;
            }
          }
          job['payload'] = _sendFileBytes;
          job['imageIndex'] =
              _selectedImage >= 0 ? _images[_selectedImage].index : 1;
          break;
      }
    } catch (e) {
      _appendLog('Error preparing job: $e');
      return;
    }

    setState(() {
      _busy = true;
      _progress = null;
      _status = 'Running...';
      _log.clear();
    });
    _worker?.start(job);
  }

  // -- UI -------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final s = _settings;
    return Scaffold(
      appBar: AppBar(
        title: const Text('SendDisk'),
        actions: [
          TextButton.icon(
            onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ImageManagerPage())),
            icon: const Icon(Icons.folder_copy),
            label: const Text('Image Manager'),
          ),
          const SizedBox(width: 8),
          TextButton.icon(
            onPressed: () => SettingsDialog.show(context, s).then((_) {
              _save();
              setState(() {});
            }),
            icon: const Icon(Icons.settings),
            label: const Text('Settings'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Action Mode
            Row(
              children: [
                const SizedBox(width: 100, child: Text('Action Mode')),
                Expanded(
                  child: DropdownButtonFormField<int>(
                    initialValue: s.mode,
                    isExpanded: true,
                    items: [
                      for (var i = 0; i < _modes.length; i++)
                        DropdownMenuItem(
                            value: i, child: Text(_modes[i].$2)),
                    ],
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => s.mode = v ?? 0),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 100),
              child: Text(_modes[s.mode].$3,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
            const Divider(height: 24),

            // Mode-specific fields
            Expanded(child: _modeBody()),

            // Log
            Expanded(
              flex: 2,
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.grey.shade400),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: ListView.builder(
                  controller: _logCtrl,
                  padding: const EdgeInsets.all(8),
                  itemCount: _log.length,
                  itemBuilder: (_, i) => Text(_log[i],
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 12)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: Text(_status)),
                if (_busy)
                  OutlinedButton(
                    onPressed: () => _worker?.cancel(),
                    child: const Text('Cancel'),
                  ),
                const SizedBox(width: 12),
                FilledButton(
                  onPressed: _busy ? null : _run,
                  child: const Text('Run'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _modeBody() {
    switch (_mode) {
      case JobType.loader88:
        return _instructionPane(const [
          'Transfers XDISK2.BAS (the xdisk88 server) to the PC-88.',
          '',
          '1. Connect the PC-88 with an RS-232C cross (reverse) cable.',
          '2. On the 88, run:  LOAD "COM:N81X"',
          '3. Press Run here. The program loads on the 88.',
          '4. When it finishes, type RUN on the 88 — it becomes the server.',
        ]);
      case JobType.loader80:
        return _instructionPane(const [
          'Transfers the initial loader RSLOAD.BAS to the PC-8001mkII/SR '
              '(fixed at 9600 bps).',
          '',
          '1. On the 80mkII/SR, run:  width 80:term a,0,1,0',
          '2. Press Run here to send RSLOAD.BAS.',
          '3. On the 80: press GRPH+B, move the cursor 9 times, '
              'then press RETURN 8 times.',
          '4. Use "PC-88 Transmit Loader" with the N80 XDISK2.BAS to send '
              'the server program (G9000 must be running on the 80).',
        ]);
      case JobType.romReceive:
        return _folderRow();
      case JobType.diskReceive:
        return ListView(
          children: [
            _folderRow(),
            _fileRow(label: 'File name'),
            Row(
              children: [
                const SizedBox(width: 100, child: Text('Disk name')),
                Expanded(
                  child: TextField(
                    controller: _diskTitleCtrl,
                    maxLength: 16,
                    decoration: const InputDecoration(
                        counterText: '', hintText: 'Disk title'),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: CheckboxListTile(
                    title: const Text('Protect'),
                    value: _settings.protect,
                    onChanged: (v) =>
                        setState(() => _settings.protect = v ?? false),
                  ),
                ),
                Expanded(child: _driveDropdown()),
                Expanded(child: _mediaDropdown()),
              ],
            ),
          ],
        );
      case JobType.diskSend:
        return ListView(
          children: [
            Row(
              children: [
                const SizedBox(width: 100, child: Text('File name')),
                Expanded(
                  child: TextField(
                    controller: _fileNameCtrl,
                    onChanged: (_) => _save(),
                    decoration:
                        const InputDecoration(hintText: 'disk image (.d88)'),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.folder_open),
                  onPressed: _busy ? null : _pickSendFile,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox(width: 100, child: Text('Disk image')),
                Expanded(child: _driveDropdown()),
                Expanded(child: Container()),
              ],
            ),
            const SizedBox(height: 8),
            const Text('Disk Image List'),
            Container(
              height: 160,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.grey.shade400),
                borderRadius: BorderRadius.circular(4),
              ),
              child: _images.isEmpty
                  ? const Center(child: Text('(no images)'))
                  : ListView.builder(
                      itemCount: _images.length,
                      itemBuilder: (_, i) {
                        final im = _images[i];
                        return ListTile(
                          dense: true,
                          selected: i == _selectedImage,
                          title: Text(
                              '${im.index}: ${im.title.isEmpty ? '(untitled)' : im.title}'),
                          subtitle: Text('${im.size} bytes'),
                          onTap: () => setState(() => _selectedImage = i),
                        );
                      },
                    ),
            ),
          ],
        );
    }
  }

  Widget _instructionPane(List<String> lines) => ListView(
        padding: const EdgeInsets.all(8),
        children: [for (final l in lines) Text(l)],
      );

  Widget _folderRow() => Row(
        children: [
          const SizedBox(width: 100, child: Text('Output Folder')),
          Expanded(
            child: TextField(
              controller: _outputFolderCtrl,
              onChanged: (_) => _save(),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.folder_open),
            onPressed: _busy ? null : _pickOutputFolder,
          ),
        ],
      );

  Widget _fileRow({required String label}) => Row(
        children: [
          SizedBox(width: 100, child: Text(label)),
          Expanded(
            child: TextField(
              controller: _fileNameCtrl,
              onChanged: (_) => _save(),
              decoration: const InputDecoration(hintText: 'image.d88'),
            ),
          ),
        ],
      );

  Widget _driveDropdown() => Row(
        children: [
          const Text('Drive'),
          const SizedBox(width: 8),
          DropdownButton<int>(
            value: _settings.drive,
            items: const [
              DropdownMenuItem(value: 1, child: Text('1')),
              DropdownMenuItem(value: 2, child: Text('2')),
            ],
            onChanged: (v) => setState(() => _settings.drive = v ?? 1),
          ),
        ],
      );

  Widget _mediaDropdown() => Row(
        children: [
          const Text('Media'),
          const SizedBox(width: 8),
          DropdownButton<int>(
            value: _settings.media,
            items: const [
              DropdownMenuItem(value: -1, child: Text('Auto')),
              DropdownMenuItem(value: 0, child: Text('2D')),
              DropdownMenuItem(value: 1, child: Text('2DD')),
              DropdownMenuItem(value: 3, child: Text('2HD')),
            ],
            onChanged: (v) => setState(() => _settings.media = v ?? -1),
          ),
        ],
      );
}
