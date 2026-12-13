import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../fs/diskfs.dart';
import '../fs/fat12.dart';
import '../fs/n88fs.dart';
import '../protocol/d88.dart';
import '../settings.dart';

/// Explorer-style disk image manager: open a .d88 image, browse its
/// filesystem, and extract / add / delete files.
class ImageManagerPage extends StatefulWidget {
  const ImageManagerPage({super.key});

  @override
  State<ImageManagerPage> createState() => _ImageManagerPageState();
}

class _ImageManagerPageState extends State<ImageManagerPage> {
  String? _path;
  Uint8List? _fileBytes;
  List<D88ImageInfo> _images = [];
  int _imageIndex = -1;
  D88Image? _image;
  DiskFS? _fs;
  String? _fsError;
  List<DiskEntry> _entries = [];
  int _selected = -1;
  bool _dirty = false;
  bool _sectorView = false;

  // sector viewer state
  int _svTrack = 0;
  int _svSector = 0;

  AppSettings? _settings;

  @override
  void initState() {
    super.initState();
    AppSettings.load().then((s) => _settings = s);
  }

  /// The remembered folder for file pickers — falls back to the
  /// picker's default (user root) when nothing is remembered or the
  /// folder no longer exists.
  String? get _initialDir {
    final d = _settings?.lastDir;
    return d != null && d.isNotEmpty && Directory(d).existsSync()
        ? d
        : null;
  }

  void _rememberDirOf(String? path) {
    if (path == null || _settings == null) return;
    final dir = p.dirname(path);
    if (dir == _settings!.lastDir) return;
    _settings!.lastDir = dir;
    _settings!.save();
  }

  // -- loading ------------------------------------------------------------

  Future<void> _open() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: 'Open disk image',
      type: FileType.custom,
      allowedExtensions: ['d88', 'D88'],
      initialDirectory: _initialDir,
    );
    if (res.isEmpty) return;
    final f = res.single;
    _rememberDirOf(f.path);
    final bytes = f.path != null
        ? await File(f.path!).readAsBytes()
        : await f.xFile.readAsBytes();
    setState(() {
      _path = f.path;
      _fileBytes = bytes;
      _images = D88Image.listImages(bytes);
      _dirty = false;
      _sectorView = false;
    });
    _loadImage(_images.isEmpty ? -1 : 0);
  }

  void _loadImage(int i) {
    setState(() {
      _imageIndex = i;
      _selected = -1;
      _entries = [];
      _fs = null;
      _fsError = null;
      _image = null;
      _sectorView = false;
    });
    if (i < 0 || _fileBytes == null) return;
    try {
      final img = D88Image.parse(_fileBytes!, _images[i].offset);
      final fs = N88FileSystem.open(img) ?? Fat12FileSystem.open(img);
      setState(() {
        _image = img;
        if (fs == null) {
          _fsError =
              'No supported filesystem found. This image may use a '
              'custom or protected format (common for game disks) — '
              'use Sector view to inspect it.';
          _sectorView = true;
        } else {
          _fs = fs;
          _entries = fs.listFiles();
        }
      });
    } catch (e) {
      setState(() => _fsError = 'Unable to read image: $e');
    }
  }

  void _refresh() =>
      setState(() => _entries = _fs?.listFiles() ?? []);

  // -- actions ------------------------------------------------------------

  Future<void> _extract() async {
    final e = _entries[_selected];
    try {
      final out = await FilePicker.saveFile(
        dialogTitle: 'Extract ${e.displayName}',
        fileName: e.displayName,
        bytes: _fs!.readFile(e),
        initialDirectory: _initialDir,
      );
      if (out == null) return;
      if (out.scheme == 'file') _rememberDirOf(out.toFilePath());
      _snack('Extracted ${e.displayName} (${_fs!.fileSize(e)} bytes)');
    } catch (err) {
      _snack('Extract failed: $err');
    }
  }

  Future<void> _addFiles() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: 'Add file(s) to image',
      initialDirectory: _initialDir,
    );
    if (res.isEmpty) return;
    _rememberDirOf(res.first.path);
    for (final f in res) {
      final data = f.path != null
          ? await File(f.path!).readAsBytes()
          : await f.xFile.readAsBytes();
      final spec = await _askAddOptions(f.name);
      if (spec == null) continue; // skipped by user
      try {
        _fs!.addFile(spec.name, data, spec.attr, addr: spec.addr);
        _dirty = true;
      } catch (err) {
        _snack('Cannot add ${spec.name}: $err');
      }
    }
    _refresh();
  }

  Future<_AddSpec?> _askAddOptions(String hostName) {
    final n88 = _fs!.typedWrites;
    final nameCtrl = TextEditingController(
        text: n88
            ? N88FileSystem.suggestName(hostName)
            : Fat12FileSystem.suggestName(hostName));
    final addrCtrl = TextEditingController(text: 'C000');
    var type = N88FileSystem.attrAscii;
    var prot = false;
    return showDialog<_AddSpec>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          title: Text('Add "$hostName"'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(
                    labelText: n88
                        ? 'Disk file name (NAME.EXT, max 6.3)'
                        : 'File name (NAME.EXT, max 8.3)'),
              ),
              if (n88) ...[
                const SizedBox(height: 8),
                DropdownButtonFormField<int>(
                  initialValue: type,
                  decoration:
                      const InputDecoration(labelText: 'File type'),
                  items: const [
                    DropdownMenuItem(
                        value: N88FileSystem.attrAscii,
                        child: Text('ASCII text')),
                    DropdownMenuItem(
                        value: N88FileSystem.attrBas,
                        child: Text('BASIC (tokenized)')),
                    DropdownMenuItem(
                        value: N88FileSystem.attrBin,
                        child: Text('Machine code')),
                  ],
                  onChanged: (v) =>
                      setSt(() => type = v ?? N88FileSystem.attrAscii),
                ),
                if (type == N88FileSystem.attrBin)
                  TextField(
                    controller: addrCtrl,
                    decoration: const InputDecoration(
                        labelText: 'Load address (hex)'),
                  ),
                CheckboxListTile(
                  title: const Text('Protected (,P)'),
                  value: prot,
                  onChanged: (v) => setSt(() => prot = v ?? false),
                  contentPadding: EdgeInsets.zero,
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Skip'),
            ),
            FilledButton(
              onPressed: () {
                final name = nameCtrl.text.trim();
                final attr =
                    type | (prot ? N88FileSystem.attrProt : 0);
                final addr =
                    int.tryParse(addrCtrl.text.trim(), radix: 16);
                Navigator.of(ctx)
                    .pop(_AddSpec(name, attr, addr));
              },
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _delete() async {
    final e = _entries[_selected];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete file'),
        content: Text('Delete ${e.displayName} from the image?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      _fs!.deleteFile(e);
      setState(() {
        _dirty = true;
        _selected = -1;
      });
      _refresh();
    } catch (err) {
      _snack('Delete failed: $err');
    }
  }

  void _enterDir(DiskEntry e) {
    final sub = _fs!.enterDirectory(e);
    if (sub == null) return;
    setState(() {
      _fs = sub;
      _selected = -1;
      _entries = sub.listFiles();
    });
  }

  void _leaveDir() {
    final par = _fs!.parentDirectory();
    if (par == null) return;
    setState(() {
      _fs = par;
      _selected = -1;
      _entries = par.listFiles();
    });
  }

  /// Serializes the current image. For multi-image files the modified
  /// image is spliced back into the container at its original offset.
  Uint8List _serialize() {
    final imgBytes = _image!.write();
    if (_fileBytes == null || _imageIndex < 0) return imgBytes;
    final info = _images[_imageIndex];
    final out = BytesBuilder();
    out.add(_fileBytes!.sublist(0, info.offset));
    out.add(imgBytes);
    final tail = info.offset + info.size;
    if (tail < _fileBytes!.length) {
      out.add(_fileBytes!.sublist(tail));
    }
    return out.toBytes();
  }

  Future<void> _save({bool saveAs = false}) async {
    final bytes = _serialize();
    try {
      String? out = _path;
      if (saveAs || out == null) {
        final uri = await FilePicker.saveFile(
          dialogTitle: 'Save disk image',
          fileName:
              _path == null ? 'disk.d88' : p.basename(_path!),
          bytes: bytes,
          initialDirectory: _initialDir,
        );
        if (uri == null) return;
        if (uri.scheme == 'file') _rememberDirOf(uri.toFilePath());
        out = uri.scheme == 'file' ? uri.toFilePath() : uri.toString();
      } else {
        await File(out).writeAsBytes(bytes);
        _fileBytes = bytes;
        _images = D88Image.listImages(bytes);
      }
      setState(() {
        _dirty = false;
        _path = out;
      });
      _snack('Saved $out');
    } catch (err) {
      _snack('Save failed: $err');
    }
  }

  void _snack(String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  // -- UI -----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Disk Image Manager')),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _open,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Open Image'),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _path ?? 'No image open',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_images.length > 1) ...[
                  const Text('Image:'),
                  const SizedBox(width: 8),
                  DropdownButton<int>(
                    value: _imageIndex,
                    items: [
                      for (var i = 0; i < _images.length; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Text(
                              '${_images[i].index}: ${_images[i].title.isEmpty ? "(untitled)" : _images[i].title}'),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) _loadImage(v);
                    },
                  ),
                ],
                const SizedBox(width: 12),
                if (_image != null)
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(
                          value: false,
                          icon: Icon(Icons.folder),
                          label: Text('Files')),
                      ButtonSegment(
                          value: true,
                          icon: Icon(Icons.grid_on),
                          label: Text('Sector view')),
                    ],
                    selected: {_sectorView},
                    onSelectionChanged: (s) =>
                        setState(() => _sectorView = s.single),
                  ),
              ],
            ),
            if (_dirty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('Modified — not yet saved',
                    style: TextStyle(color: Colors.orange.shade800)),
              ),
            const SizedBox(height: 8),
            Expanded(child: _sectorView ? _sectorBody() : _body()),
            const SizedBox(height: 8),
            _statusBar(),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton(
                  onPressed: _fs != null && _selected >= 0 ? _extract : null,
                  child: const Text('Extract'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _fs != null ? _addFiles : null,
                  child: const Text('Add Files…'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _fs != null && _selected >= 0 ? _delete : null,
                  child: const Text('Delete'),
                ),
                const Spacer(),
                OutlinedButton(
                  onPressed:
                      _fs != null && _dirty ? () => _save(saveAs: true) : null,
                  child: const Text('Save As…'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _fs != null && _dirty && _path != null
                      ? () => _save()
                      : null,
                  child: const Text('Save'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_fileBytes == null) {
      return const Center(child: Text('Open a .D88 disk image to begin.'));
    }
    if (_fsError != null) {
      return Center(
        child: Text(_fsError!, textAlign: TextAlign.center),
      );
    }
    final inSubdir = _fs!.parentDirectory() != null;
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade400),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        children: [
          Container(
            color: Colors.grey.shade200,
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                if (inSubdir)
                  InkWell(
                    onTap: _leaveDir,
                    child: const Text('.. (up)',
                        style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.blue)),
                  ),
                const Expanded(
                    child: Text('File',
                        style:
                            TextStyle(fontWeight: FontWeight.bold))),
                const SizedBox(
                    width: 60,
                    child: Text('Type',
                        style:
                            TextStyle(fontWeight: FontWeight.bold))),
                const SizedBox(
                    width: 60,
                    child: Text('Cluster',
                        style:
                            TextStyle(fontWeight: FontWeight.bold))),
                const SizedBox(
                    width: 90,
                    child: Text('Size',
                        style:
                            TextStyle(fontWeight: FontWeight.bold))),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _entries.isEmpty
                ? const Center(child: Text('(empty directory)'))
                : ListView.builder(
                    itemCount: _entries.length,
                    itemBuilder: (_, i) {
                      final e = _entries[i];
                      return InkWell(
                        onTap: () => setState(() => _selected = i),
                        onDoubleTap:
                            e.isDirectory ? () => _enterDir(e) : null,
                        child: Container(
                          color: i == _selected
                              ? Theme.of(context)
                                  .colorScheme
                                  .primaryContainer
                              : null,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 7),
                          child: Row(
                            children: [
                              Icon(
                                  e.isDirectory
                                      ? Icons.folder
                                      : Icons.description,
                                  size: 16),
                              const SizedBox(width: 6),
                              Expanded(
                                  child: Text(e.displayName,
                                      style: const TextStyle(
                                          fontFamily: 'monospace'))),
                              SizedBox(
                                  width: 60,
                                  child: Text(e.typeName)),
                              SizedBox(
                                  width: 60,
                                  child: Text('${e.cluster}')),
                              SizedBox(
                                  width: 90,
                                  child: Text(e.isDirectory
                                      ? ''
                                      : '${_fs!.fileSize(e)}')),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  // -- sector view ----------------------------------------------------------

  List<D88Sector> get _svSectors =>
      _image == null || _svTrack >= _image!.tracks.length
          ? const []
          : _image!.tracks[_svTrack].sectors;

  Widget _sectorBody() {
    final tracks = <int>[
      for (var t = 0; t < (_image?.tracks.length ?? 0); t++)
        if (_image!.tracks[t].sectors.isNotEmpty) t
    ];
    if (_svSector >= _svSectors.length) _svSector = 0;
    final sec = _svSectors.isEmpty ? null : _svSectors[_svSector];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Text('Track:'),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: tracks.contains(_svTrack) ? _svTrack : null,
              hint: const Text('—'),
              items: [
                for (final t in tracks)
                  DropdownMenuItem(
                      value: t,
                      child: Text(
                          '$t (cyl ${t >> 1}${t.isOdd ? " head 1" : ""})')),
              ],
              onChanged: (v) => setState(() {
                _svTrack = v ?? 0;
                _svSector = 0;
              }),
            ),
            const SizedBox(width: 16),
            const Text('Sector:'),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: _svSectors.isEmpty ? null : _svSector,
              items: [
                for (var i = 0; i < _svSectors.length; i++)
                  DropdownMenuItem(
                      value: i,
                      child: Text(
                          'r${_svSectors[i].r} (${_svSectors[i].length}B)')),
              ],
              onChanged: (v) =>
                  setState(() => _svSector = v ?? 0),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: Colors.grey.shade400),
              borderRadius: BorderRadius.circular(4),
            ),
            padding: const EdgeInsets.all(8),
            child: sec == null
                ? const Center(child: Text('(no sectors)'))
                : SingleChildScrollView(
                    child: SelectableText(
                      _hexDump(sec.data),
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 12),
                    ),
                  ),
          ),
        ),
      ],
    );
  }

  static String _hexDump(Uint8List data) {
    final b = StringBuffer();
    for (var off = 0; off < data.length; off += 16) {
      b.write(off.toRadixString(16).padLeft(4, '0'));
      b.write('  ');
      for (var i = 0; i < 16; i++) {
        if (off + i < data.length) {
          b.write(data[off + i].toRadixString(16).padLeft(2, '0'));
        } else {
          b.write('  ');
        }
        b.write(i == 7 ? '  ' : ' ');
      }
      b.write('  ');
      for (var i = 0; i < 16 && off + i < data.length; i++) {
        final c = data[off + i];
        b.write(c >= 0x20 && c < 0x7f ? String.fromCharCode(c) : '.');
      }
      b.writeln();
    }
    return b.toString();
  }

  Widget _statusBar() {
    if (_fs == null) {
      return SizedBox(
          height: 20,
          child: _fsError != null ? Text(_fsError!) : null);
    }
    final free = _fs!.freeBytes;
    final tot = _fs!.totalBytes;
    return Text(
      '${_fs!.fsName} — ${_entries.length} file(s), '
      '${free ~/ 1024} KB free of ${tot ~/ 1024} KB',
      style: Theme.of(context).textTheme.bodySmall,
    );
  }
}

class _AddSpec {
  _AddSpec(this.name, this.attr, this.addr);
  final String name;
  final int attr;
  final int? addr;
}
