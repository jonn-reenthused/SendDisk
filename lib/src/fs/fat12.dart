import 'dart:typed_data';

import '../protocol/d88.dart';
import 'diskfs.dart';

/// MS-DOS FAT12 filesystem on a D88 image (PC-8801 MS-DOS disks and any
/// other DOS-formatted media). Supports the root directory and nested
/// subdirectories.
class Fat12FileSystem implements DiskFS {
  static const _bpsAllowed = [128, 256, 512, 1024, 2048, 4096];

  @override
  final D88Image image;

  /// Cluster of the directory being viewed; 0 = root directory.
  final int _dirCluster;
  final Fat12FileSystem? _parent;

  // BPB geometry
  final int bps;
  final int spc;
  final int resSectors;
  final int numFats;
  final int rootEntries;
  final int totalSectors;
  final int mediaByte;
  final int sectorsPerFat;
  final int spt;
  final int heads;

  /// (c,h,r) -> sector matching [bps].
  final Map<int, D88Sector> _sectorMap = {};

  late final int firstFatSector;
  late final int rootDirSector;
  late final int rootDirSectors;
  late final int dataSector;
  late final int dataClusters;
  late Uint8List _fat;

  Fat12FileSystem._(this.image, this._dirCluster, this._parent, this.bps,
      this.spc, this.resSectors, this.numFats, this.rootEntries,
      this.totalSectors, this.mediaByte, this.sectorsPerFat, this.spt,
      this.heads);

  static int _key(int c, int h, int r) => (c * 8 + h) * 64 + r;

  /// Returns a FAT12 view of [image] or null when the boot sector does
  /// not carry a plausible BPB.
  static Fat12FileSystem? open(D88Image image) {
    // Boot sector = first 256+ byte sector of track 0 head 0.
    D88Sector? boot;
    outer:
    for (final t in image.tracks) {
      for (final s in t.sectors) {
        if (s.c == 0 && s.h == 0 && s.r == 1 &&
            s.length >= 32 && s.deleted == 0) {
          boot = s;
          break outer;
        }
      }
    }
    if (boot == null) return null;
    final b = boot.data;
    final bps = b[11] | b[12] << 8;
    final spc = b[13];
    final res = b[14] | b[15] << 8;
    final nfats = b[16];
    final rootEnts = b[17] | b[18] << 8;
    var totSec = b[19] | b[20] << 8;
    final media = b[21];
    final spf = b[22] | b[23] << 8;
    final spt = b[24] | b[25] << 8;
    final heads = b[26] | b[27] << 8;
    if (totSec == 0) {
      totSec = b[32] | b[33] << 8 | b[34] << 16 | b[35] << 24;
    }
    if (!_bpsAllowed.contains(bps) ||
        spc == 0 || spc & (spc - 1) != 0 ||
        res < 1 || nfats < 1 || nfats > 4 ||
        rootEnts == 0 || (rootEnts * 32) % bps != 0 ||
        media < 0xf0 || spf == 0 ||
        totSec == 0 || spt == 0 || spt > 63 ||
        heads == 0 || heads > 8) {
      return null;
    }
    final fs = Fat12FileSystem._(image, 0, null, bps, spc, res, nfats,
        rootEnts, totSec, media, spf, spt, heads);
    return fs._init() ? fs : null;
  }

  bool _init() {
    for (final t in image.tracks) {
      for (final s in t.sectors) {
        if (s.length != bps || s.deleted != 0) continue;
        _sectorMap.putIfAbsent(_key(s.c, s.h, s.r), () => s);
      }
    }
    firstFatSector = resSectors;
    rootDirSector = resSectors + numFats * sectorsPerFat;
    rootDirSectors = (rootEntries * 32 + bps - 1) ~/ bps;
    dataSector = rootDirSector + rootDirSectors;
    dataClusters = (totalSectors - dataSector) ~/ spc;
    if (dataClusters <= 0) return false;
    // First FAT copy: byte 0 should be the media descriptor followed by
    // 0xFFs. Reject otherwise — protects against random boot code that
    // happens to contain plausible-looking BPB numbers.
    final fat0 = _readLba(firstFatSector);
    if (fat0 == null || fat0[0] != mediaByte ||
        fat0[1] != 0xff || fat0[2] != 0xff) {
      return false;
    }
    _fat = Uint8List(sectorsPerFat * bps);
    for (var i = 0; i < sectorsPerFat; i++) {
      _fat.setAll(i * bps, _readLba(firstFatSector + i)!);
    }
    // At least the root dir sectors must exist in the image.
    for (var i = 0; i < rootDirSectors; i++) {
      if (_readLba(rootDirSector + i) == null) return false;
    }
    return true;
  }

  @override
  String get fsName =>
      'MS-DOS FAT12 (${bps}B/sector${spc > 1 ? ', $spc/cluster' : ''})';

  @override
  bool get typedWrites => false;

  Uint8List? _readLba(int lba) {
    final c = lba ~/ (spt * heads);
    final h = (lba ~/ spt) % heads;
    final r = lba % spt + 1;
    return _sectorMap[_key(c, h, r)]?.data;
  }

  void _writeLba(int lba, List<int> data) {
    final c = lba ~/ (spt * heads);
    final h = (lba ~/ spt) % heads;
    final r = lba % spt + 1;
    final s = _sectorMap[_key(c, h, r)];
    if (s == null) throw StateError('missing sector lba $lba');
    s.data.setAll(0, data);
    if (data.length < bps) s.data.fillRange(data.length, bps, 0);
  }

  // -- FAT ----------------------------------------------------------------

  int _fatGet(int c) {
    final o = c + (c >> 1);
    final v = _fat[o] | _fat[o + 1] << 8;
    return c.isEven ? v & 0x0fff : v >> 4;
  }

  void _fatSet(int c, int v) {
    final o = c + (c >> 1);
    if (c.isEven) {
      _fat[o] = v & 0xff;
      _fat[o + 1] = (_fat[o + 1] & 0xf0) | (v >> 8);
    } else {
      _fat[o] = (_fat[o] & 0x0f) | (v << 4 & 0xf0);
      _fat[o + 1] = v >> 4;
    }
  }

  void _commitFat() {
    for (var f = 0; f < numFats; f++) {
      for (var i = 0; i < sectorsPerFat; i++) {
        _writeLba(firstFatSector + f * sectorsPerFat + i,
            _fat.sublist(i * bps, (i + 1) * bps));
      }
    }
  }

  List<int> _chain(int start) {
    final out = <int>[];
    var c = start;
    for (var i = 0; i < dataClusters + 8; i++) {
      if (c < 2 || c >= 0xff8) break;
      if (c - 2 >= dataClusters) break;
      out.add(c);
      c = _fatGet(c);
    }
    return out;
  }

  int _alloc() {
    for (var c = 2; c < dataClusters + 2; c++) {
      if (_fatGet(c) == 0) return c;
    }
    throw StateError('disk full');
  }

  // -- directory ----------------------------------------------------------

  /// Returns the dir as a list of (kind, index) blocks: for root, sector
  /// LBAs; for a subdirectory, cluster numbers.
  List<int> get _dirBlocks {
    if (_dirCluster == 0) {
      return List.generate(rootDirSectors, (i) => rootDirSector + i);
    }
    return _chain(_dirCluster);
  }

  Uint8List _dirBlockData(int block) {
    if (_dirCluster == 0) {
      final s = _readLba(block);
      if (s == null) throw StateError('missing dir sector');
      return s;
    }
    final out = BytesBuilder();
    for (var i = 0; i < spc; i++) {
      final lba = dataSector + (block - 2) * spc + i;
      final s = _readLba(lba);
      if (s == null) throw StateError('missing cluster sector');
      out.add(s);
    }
    return out.toBytes();
  }

  void _dirBlockWrite(int block, List<int> data) {
    if (_dirCluster == 0) {
      _writeLba(block, data);
      return;
    }
    for (var i = 0; i < spc; i++) {
      final lba = dataSector + (block - 2) * spc + i;
      _writeLba(lba, data.sublist(i * bps,
          (i + 1) * bps > data.length ? data.length : (i + 1) * bps));
    }
  }

  @override
  List<Fat12Entry> listFiles() {
    final out = <Fat12Entry>[];
    final blocks = _dirBlocks;
    for (var bi = 0; bi < blocks.length; bi++) {
      final sec = _dirBlockData(blocks[bi]);
      for (var i = 0; i * 32 + 32 <= sec.length; i++) {
        final e = sec.sublist(i * 32, i * 32 + 32);
        if (e[0] == 0x00) return out;
        if (e[0] == 0xe5) continue;
        final attr = e[11];
        if (attr == 0x0f) continue; // LFN
        if (attr & 0x08 != 0) continue; // volume label
        final name = decodeFileName(e.sublist(0, 8));
        final ext = decodeFileName(e.sublist(8, 11));
        if (name == '.' || name == '..') continue;
        out.add(Fat12Entry(
          name: name,
          ext: ext,
          attr: attr,
          cluster: e[26] | e[27] << 8,
          size: e[28] | e[29] << 8 | e[30] << 16 | e[31] << 24,
          blockIndex: bi,
          entryIndex: i,
        ));
      }
    }
    return out;
  }

  @override
  DiskFS? enterDirectory(DiskEntry e) {
    if (e is! Fat12Entry || !e.isDirectory) return null;
    return Fat12FileSystem._(image, e.cluster, this, bps, spc, resSectors,
        numFats, rootEntries, totalSectors, mediaByte, sectorsPerFat,
        spt, heads)
      .._shareInit(this);
  }

  void _shareInit(Fat12FileSystem src) {
    firstFatSector = src.firstFatSector;
    rootDirSector = src.rootDirSector;
    rootDirSectors = src.rootDirSectors;
    dataSector = src.dataSector;
    dataClusters = src.dataClusters;
    _fat = src._fat;
    _sectorMap.addAll(src._sectorMap);
  }

  @override
  DiskFS? parentDirectory() => _parent;

  @override
  int get freeBytes {
    var n = 0;
    for (var c = 2; c < dataClusters + 2; c++) {
      if (_fatGet(c) == 0) n++;
    }
    return n * spc * bps;
  }

  @override
  int get totalBytes => dataClusters * spc * bps;

  // -- files ----------------------------------------------------------------

  @override
  Uint8List readFile(DiskEntry e) {
    final fe = e as Fat12Entry;
    if (fe.isDirectory || fe.size == 0) return Uint8List(0);
    final out = BytesBuilder();
    for (final c in _chain(fe.cluster)) {
      for (var i = 0; i < spc; i++) {
        final s = _readLba(dataSector + (c - 2) * spc + i);
        if (s == null) break;
        out.add(s);
      }
      if (out.length >= fe.size) break;
    }
    final b = out.toBytes();
    return fe.size <= b.length ? b.sublist(0, fe.size) : b;
  }

  @override
  int fileSize(DiskEntry e) => (e as Fat12Entry).size;

  /// Converts a host name to the raw 11-byte FAT name (Shift-JIS
  /// encoded; limits are byte counts). Throws on bad names.
  static Uint8List fileKey83(String name) {
    final dot = name.lastIndexOf('.');
    final n = (dot < 0 ? name : name.substring(0, dot)).trim().toUpperCase();
    final x = (dot < 0 ? '' : name.substring(dot + 1)).trim().toUpperCase();
    final nb = encodeFileName(n);
    final xb = encodeFileName(x);
    const illegal = '"*+,/:;<=>?[\\]|';
    for (final c in nb.followedBy(xb)) {
      if (c == 0x20 || c == 0x7f || illegal.codeUnits.contains(c)) {
        throw ArgumentError('bad character in DOS file name "$name"');
      }
    }
    if (nb.isEmpty || nb.length > 8 || xb.length > 3) {
      throw ArgumentError('bad DOS file name "$name" (max 8.3 bytes)');
    }
    final key = Uint8List(11)..fillRange(0, 11, 0x20);
    key.setAll(0, nb);
    key.setAll(8, xb);
    return key;
  }

  /// Suggested DOS name for a host file name.
  static String suggestName(String hostName) {
    final dot = hostName.lastIndexOf('.');
    var n = dot < 0 ? hostName : hostName.substring(0, dot);
    var x = dot < 0 ? '' : hostName.substring(dot + 1);
    n = n.toUpperCase().replaceAll(RegExp(r"[^A-Z0-9!#$%&'()\[\]@^_`{}~-]"), '_');
    x = x.toUpperCase().replaceAll(RegExp(r"[^A-Z0-9!#$%&'()\[\]@^_`{}~-]"), '_');
    if (n.length > 8) n = n.substring(0, 8);
    if (x.length > 3) x = x.substring(0, 3);
    return x.isEmpty ? n : '$n.$x';
  }

  @override
  void addFile(String name, Uint8List data, int type, {int? addr}) {
    final key = fileKey83(name);
    final blocks = _dirBlocks;
    int? slotBlock, slotIndex;
    for (var bi = 0; bi < blocks.length; bi++) {
      final sec = _dirBlockData(blocks[bi]);
      for (var i = 0; i * 32 + 32 <= sec.length; i++) {
        final b0 = sec[i * 32];
        var same = true;
        for (var k = 0; k < 11; k++) {
          if (sec[i * 32 + k] != key[k]) same = false;
        }
        if (same && b0 != 0x00 && b0 != 0xe5) {
          throw StateError('file already exists: $name');
        }
        if (slotBlock == null && (b0 == 0x00 || b0 == 0xe5)) {
          slotBlock = bi;
          slotIndex = i;
        }
        if (b0 == 0x00) break;
      }
      if (slotBlock != null) break;
    }
    if (slotBlock == null) {
      throw StateError('directory full');
    }

    final clustersNeeded = (data.length + spc * bps - 1) ~/ (spc * bps);
    var first = 0;
    var prev = 0;
    final body = data.isEmpty ? Uint8List(1) : data;
    for (var off = 0;
        off < body.length || (off == 0 && clustersNeeded == 0);
        off += spc * bps) {
      final end = off + spc * bps;
      var chunk =
          body.sublist(off, end > body.length ? body.length : end);
      final c = _alloc();
      if (chunk.length < spc * bps) {
        final padded = Uint8List(spc * bps);
        padded.setAll(0, chunk);
        chunk = padded;
      }
      for (var i = 0; i < spc; i++) {
        _writeLba(dataSector + (c - 2) * spc + i,
            chunk.sublist(i * bps, (i + 1) * bps));
      }
      if (prev == 0) {
        first = c;
      } else {
        _fatSet(prev, c);
      }
      _fatSet(c, 0xfff);
      prev = c;
      if (off + spc * bps >= body.length) break;
    }
    _commitFat();

    final sec = _dirBlockData(blocks[slotBlock]);
    final e = Uint8List(32);
    e.setAll(0, key);
    e[11] = 0x20;
    final bd = ByteData.view(e.buffer);
    bd.setUint16(22, 0, Endian.little); // time
    bd.setUint16(24, 0x0021, Endian.little); // 1980-01-01
    bd.setUint16(26, first, Endian.little);
    bd.setUint32(28, data.length, Endian.little);
    final blockData = Uint8List.fromList(sec);
    blockData.setAll(slotIndex! * 32, e);
    _dirBlockWrite(blocks[slotBlock], blockData);
  }

  @override
  void deleteFile(DiskEntry e) {
    final fe = e as Fat12Entry;
    if (fe.isDirectory) {
      final sub = enterDirectory(fe)! as Fat12FileSystem;
      if (sub.listFiles().isNotEmpty) {
        throw StateError('directory not empty: ${fe.displayName}');
      }
    }
    for (final c in _chain(fe.cluster)) {
      _fatSet(c, 0);
    }
    _commitFat();
    final blocks = _dirBlocks;
    final sec = Uint8List.fromList(_dirBlockData(blocks[fe.blockIndex]));
    sec[fe.entryIndex * 32] = 0xe5;
    _dirBlockWrite(blocks[fe.blockIndex], sec);
  }
}

class Fat12Entry extends DiskEntry {
  Fat12Entry({
    required this.name,
    required this.ext,
    required this.attr,
    required this.cluster,
    required this.size,
    required this.blockIndex,
    required this.entryIndex,
  });

  final String name;
  final String ext;
  final int attr;
  @override
  final int cluster;
  final int size;
  final int blockIndex;
  final int entryIndex;

  @override
  String get displayName => ext.isEmpty ? name : '$name.$ext';

  @override
  String get typeName => isDirectory ? 'DIR' : 'FILE';

  @override
  bool get isDirectory => attr & 0x10 != 0;
}
