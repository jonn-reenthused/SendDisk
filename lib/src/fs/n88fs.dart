import 'dart:typed_data';

import 'package:characters/characters.dart';

import '../protocol/d88.dart';
import 'diskfs.dart';

/// N88-DISK BASIC filesystem geometry variants.
///
/// From the PC-88 manual (N88-DISK BASIC(86) disk maps): the directory,
/// ID sector and FAT always share one track; clusters alternate sides in
/// cylinder-head-sector order.
class N88Geometry {
  const N88Geometry({
    required this.diskType,
    required this.name,
    required this.dirTrack,
    required this.dirSectors,
    required this.fatSector,
    required this.clusterSectors,
    required this.clusters,
    required this.surfaces,
    required this.dirClusters,
  });

  /// D88 media type byte (0x00 = 2D, 0x10 = 2DD, 0x20 = 2HD).
  final int diskType;
  final String name;

  /// Logical directory track index (cylinder * surfaces + head).
  final int dirTrack;

  /// Directory occupies sectors 1..dirSectors of the dir track.
  final int dirSectors;

  /// First FAT sector (3 copies follow); the sector before it is the
  /// ID sector.
  final int fatSector;
  final int clusterSectors;
  final int clusters;
  final int surfaces;

  /// Clusters occupied by the directory track (marked 0xFE in the FAT).
  final List<int> dirClusters;

  /// 5" double-sided double-density (320KB): dir on cyl 18 head 1,
  /// cluster = half track (8 sectors), 160 clusters.
  static const d2 = N88Geometry(
    diskType: D88.type2D,
    name: 'N88-DISK BASIC (2D)',
    dirTrack: 37,
    dirSectors: 12,
    fatSector: 14,
    clusterSectors: 8,
    clusters: 160,
    surfaces: 2,
    dirClusters: [74, 75],
  );

  /// 5" double-track double-density (640KB): dir on cyl 40 head 0,
  /// cluster = whole track (16 sectors), 160 clusters.
  static const d2dd = N88Geometry(
    diskType: D88.type2DD,
    name: 'N88-DISK BASIC (2DD)',
    dirTrack: 80,
    dirSectors: 12,
    fatSector: 14,
    clusterSectors: 16,
    clusters: 160,
    surfaces: 2,
    dirClusters: [80],
  );

  /// 5" high-density (1MB): dir on cyl 35 head 0 sectors 1-22,
  /// ID sector 23, FAT sectors 24-26, cluster = whole track
  /// (26 sectors), 154 clusters.
  static const d2hd = N88Geometry(
    diskType: D88.type2HD,
    name: 'N88-DISK BASIC (2HD)',
    dirTrack: 70,
    dirSectors: 22,
    fatSector: 24,
    clusterSectors: 26,
    clusters: 154,
    surfaces: 2,
    dirClusters: [70],
  );

  /// 5" single-sided (1D): dir on track 18, cluster = half track,
  /// 70 clusters.
  static const d1 = N88Geometry(
    diskType: D88.type2D,
    name: 'N88-DISK BASIC (1D)',
    dirTrack: 18,
    dirSectors: 12,
    fatSector: 14,
    clusterSectors: 8,
    clusters: 70,
    surfaces: 1,
    dirClusters: [36, 37],
  );

  static const candidates = [d2, d1, d2dd, d2hd];
}

/// N88-DISK BASIC filesystem on a D88 image.
///
/// Ported from DiskBasic80 tools/d88disk.py (N88-DISK BASIC compatible).
/// Directory entry (16 bytes): name[6], ext[3], attr, first cluster,
/// rsv[5].  entry[0] == 0x00 -> deleted, 0xFF -> end of directory.
/// FAT (3 copies, one byte per cluster): 0xFF free, 0xFE reserved,
/// 0xC0+n = last cluster (n sectors used), otherwise next cluster.
class N88FileSystem implements DiskFS {
  static const int sectorSize = 256;
  static const int entrySize = 16;

  static const int attrAscii = 0x00;
  static const int attrBin = 0x01;
  static const int attrProt = 0x10;
  static const int attrBas = 0x80;

  @override
  final D88Image image;
  final N88Geometry geometry;

  /// (logical track, r) -> sector.
  final Map<int, D88Sector> _sectorMap = {};

  /// logical track -> sectors ordered by R. Data clusters are read by
  /// position in this list because some dumps use shifted R numbering.
  final Map<int, List<D88Sector>> _trackSectors = {};

  /// Sector numbers of the discovered FAT copies on the dir track.
  final List<int> _fatSectors = [];

  /// Clusters covered by the actual directory track found.
  List<int> _dirClusters = const [];

  /// The directory track that was actually detected.
  int get dirTrack => _dirTrack;
  int _dirTrack = 0;

  /// Number of identical FAT copies found on the directory track.
  int get fatCopies => _fatSectors.length;

  Uint8List _fat = Uint8List(sectorSize);

  /// FAT byte for cluster 0 (diagnostics).
  int get fatByte0 => _fat[0];

  N88FileSystem._(this.image, this.geometry);

  static int _key(int trk, int r) => trk * 64 + r;

  /// Returns a filesystem view of [image], or null if it does not look
  /// like an N88-DISK BASIC formatted disk.
  static N88FileSystem? open(D88Image image) {
    // Geometries matching the media byte first; real dumps sometimes
    // carry a wrong type byte, so fall back to probing all variants.
    final byType = N88Geometry.candidates
        .where((g) => g.diskType == image.disktype)
        .followedBy(N88Geometry.candidates
            .where((g) => g.diskType != image.disktype))
        .toList();
    for (final g in byType) {
      final fs = N88FileSystem._(image, g);
      fs._buildMaps();
      if (fs._probe(g.dirTrack, true)) return fs;
    }
    // Fallback: the directory can live on a non-standard track (e.g.
    // cyl 19 head 0). Only tracks carrying the tell-tale identical-FAT
    // signature qualify — coincidental "entries" in code/data are too
    // common to trust without it. Pick the track with the most files.
    N88FileSystem? best;
    var bestEntries = -1, bestTrack = -1;
    for (final g in byType) {
      final fs = N88FileSystem._(image, g);
      fs._buildMaps();
      for (final t in fs._trackSectors.keys.toList()) {
        if (t == g.dirTrack) continue;
        if (fs._probe(t, false) && fs._probeEntries > bestEntries) {
          best = fs;
          bestEntries = fs._probeEntries;
          bestTrack = t;
        }
      }
    }
    // Re-probe the winner so its state (dir track, FAT) is consistent.
    if (best != null && !best._probe(bestTrack, false)) {
      return null; // unreachable — same input
    }
    return best;
  }

  void _buildMaps() {
    final g = geometry;
    for (var t = 0; t < image.numTracks && t < D88.numTracks; t++) {
      for (final s in image.tracks[t].sectors) {
        if (s.h >= g.surfaces) continue;
        final trk = s.c * g.surfaces + s.h;
        if (s.r < 1 || s.r > 63) continue;
        _sectorMap.putIfAbsent(_key(trk, s.r), () => s);
        _trackSectors.putIfAbsent(trk, () => []).add(s);
      }
    }
    for (final l in _trackSectors.values) {
      l.sort((a, b) => a.r.compareTo(b.r));
    }
  }

  /// Number of directory entries found by the last successful probe.
  int _probeEntries = 0;

  /// Probes [dirTrack] as a directory track for this geometry.
  /// [standard] is true for the geometry's canonical dir track, where
  /// an entry-only signature is enough; non-standard tracks require
  /// the identical-FAT signature.
  bool _probe(int dirTrack, bool standard) {
    final g = geometry;
    _fatSectors.clear();
    final dirSecs = _trackSectors[dirTrack];
    if (dirSecs == null || dirSecs.isEmpty) return false;

    // FAT discovery: a real disk keeps 2-3 identical copies, each a
    // non-uniform run of legal FAT bytes. They normally sit at
    // [fatSector..+2] but protected dumps renumber sectors, so search
    // the whole dir track for an identical pair.
    List<int>? fatData;
    for (var i = 0; i < dirSecs.length; i++) {
      final si = dirSecs[i];
      if (si.data.length < g.clusters ||
          _uniform(si.data) ||
          !_fatLegal(si.data)) {
        continue;
      }
      for (var j = i + 1; j < dirSecs.length; j++) {
        final sj = dirSecs[j];
        if (sj.data.length >= g.clusters &&
            _fatEq(si.data, sj.data, g.clusters)) {
          fatData ??= si.data;
          _fatSectors.add(sj.r);
        }
      }
      if (fatData != null) _fatSectors.insert(0, si.r);
    }
    // Fallback: a single legal FAT at the expected position (a uniform
    // fill like all-0xFF is legal but meaningless — exclude it).
    fatData ??= dirSecs
        .where((s) =>
            s.r >= g.fatSector &&
            s.r <= g.fatSector + 2 &&
            s.data.length >= g.clusters &&
            !_uniform(s.data) &&
            _fatLegal(s.data))
        .map((s) => s.data)
        .firstOrNull;

    // The ID sector sits just before the first FAT copy; exclude it
    // and the FAT copies from the directory scan.
    final skip = {..._fatSectors};
    if (_fatSectors.isNotEmpty) {
      skip.add(_fatSectors.reduce((a, b) => a < b ? a : b) - 1);
    }
    var entries = 0, sjisOk = 0, junk = 0, sawTerm = false;
    for (final s in dirSecs) {
      // Uniform fill sectors (all-0xFE pads etc.) can't hold entries;
      // an all-0xFF sector still counts as the end-of-directory mark.
      if (skip.contains(s.r) || s.data.isEmpty) continue;
      if (_uniform(s.data)) {
        if (s.data[0] == 0xff) sawTerm = true;
        continue;
      }
      for (var i = 0; i + entrySize <= s.data.length; i += entrySize) {
        final b0 = s.data[i];
        if (b0 == 0xff) {
          // The directory officially ends here — keep looking for
          // valid entries (protected disks park them past junk), but
          // post-terminator content can't count against us.
          sawTerm = true;
          continue;
        }
        if (b0 == 0x00) continue;
        if (_entryLooksValid(s.data, i)) {
          entries++;
          if (_nameWellFormed(s.data, i)) sjisOk++;
        } else if (entries > 0 && !sawTerm) {
          // Junk before the first valid entry is pad space, not
          // directory content — only count junk interleaved with or
          // (pre-terminator) after real entries.
          junk++;
        }
      }
    }
    // Accept on a strong FAT signal, or — only on the geometry's
    // canonical dir track — a directory scan whose slots are mostly
    // valid / corroborated by a legal FAT and mostly well-formed
    // Shift-JIS names.
    final fatStrong = _fatSectors.isNotEmpty;
    // Without an identical FAT pair the evidence is weaker, so demand
    // that slots be mostly valid and names mostly well-formed Shift-JIS
    // — coincidental "entries" in code/data pass neither reliably.
    final plausible =
        entries >= 2 &&
            (entries >= junk || fatData != null) &&
            sjisOk * 3 >= entries * 2 ||
        entries == 1 && junk == 0;
    if (!standard
        ? !(fatStrong && entries > 0)
        : !(fatStrong && (entries > 0 || sawTerm)) && !plausible) {
      _fatSectors.clear();
      return false;
    }
    _probeEntries = entries;
    _dirTrack = dirTrack;
    // Clusters covered by the directory track (for the allocator's
    // after-directory-first ordering).
    _dirClusters = g.clusterSectors >= 16
        ? [dirTrack]
        : [dirTrack * 2, dirTrack * 2 + 1];
    _fat = Uint8List(sectorSize)..fillRange(0, sectorSize, 0xff);
    if (fatData != null) {
      _fat.setAll(0, fatData.take(sectorSize));
    }
    return true;
  }

  static bool _uniform(List<int> d) {
    if (d.isEmpty) return false;
    for (var i = 1; i < d.length; i++) {
      if (d[i] != d[0]) return false;
    }
    return true;
  }

  /// Two FAT copies agree over the first [n] bytes (the FAT lives in
  /// the first [N88Geometry.clusters] bytes; trailing padding varies).
  static bool _fatEq(List<int> a, List<int> b, int n) {
    for (var i = 0; i < n; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Every used FAT byte must be a legal value: 0xFF free, 0xFE
  /// reserved, 0xC0+n last-cluster mark, or an in-range link.
  bool _fatLegal(List<int> f) {
    for (var c = 0; c < geometry.clusters; c++) {
      final b = f[c];
      if (b == 0xff || b == 0xfe || b < geometry.clusters) continue;
      if (b > 0xc0 && b - 0xc0 <= geometry.clusterSectors) continue;
      return false;
    }
    return true;
  }

  /// A plausible live directory slot: type bits sane, cluster in range,
  /// all name bytes printable, at least one non-space name byte.
  bool _entryLooksValid(List<int> sec, int i) {
    if (sec[i + 9] & 0x0e != 0) return false;
    if (sec[i + 10] >= geometry.clusters) return false;
    var nonSpace = false;
    for (var k = 0; k < 9; k++) {
      final c = sec[i + k];
      if (c < 0x20) return false;
      if (c != 0x20) nonSpace = true;
    }
    return nonSpace;
  }

  /// Whether the 9-byte name field is well-formed Shift-JIS: JIS X 0201
  /// single bytes (incl. 0x80-0x9F hiragana and 0xF0-0xFE font
  /// graphics), or JIS X 0208 double-byte pairs. 0xFF and a lead byte
  /// without a valid trail are malformed. Used as a confidence
  /// signal — real disks occasionally hold malformed names.
  bool _nameWellFormed(List<int> sec, int i) {
    for (var k = 0; k < 9; k++) {
      final c = sec[i + k];
      if (c == 0xff) return false;
      if (c >= 0x81 && c <= 0x9f || c >= 0xe0 && c <= 0xef) {
        // Lead byte — try to pair it with a valid trail byte.
        if (k + 1 < 9) {
          final t = sec[i + k + 1];
          if (t >= 0x40 && t <= 0x7e || t >= 0x80 && t <= 0xfc) {
            k++;
            continue;
          }
        }
        // 0x81-0x9F alone is still legal (PC-88 hiragana); a dangling
        // 0xE0-0xEF lead is malformed.
        if (c >= 0xe0) return false;
      }
    }
    return true;
  }

  @override
  String get fsName => geometry.name;

  @override
  bool get typedWrites => true;

  @override
  int get totalBytes =>
      geometry.clusters * geometry.clusterSectors * sectorSize;

  @override
  DiskFS? enterDirectory(DiskEntry e) => null;

  @override
  DiskFS? parentDirectory() => null;

  void _writeData(D88Sector s, List<int> data) {
    s.data.setAll(0, data);
    if (data.length < s.data.length) {
      s.data.fillRange(data.length, s.data.length, 0);
    }
  }

  /// Writes [data] into consecutive sectors of one track starting at
  /// position [pos] (0-based index into the track's sector list).
  /// Pads the final sector with 0.
  void _writeRun(int trk, int pos, List<int> data) {
    final secs = _trackSectors[trk];
    if (secs == null) throw StateError('missing track $trk');
    final n = (data.length + sectorSize - 1) ~/ sectorSize;
    for (var i = 0; i < n; i++) {
      if (pos + i >= secs.length) {
        throw StateError('track $trk has no sector at position ${pos + i}');
      }
      final end = (i + 1) * sectorSize;
      _writeData(secs[pos + i],
          data.sublist(i * sectorSize, end > data.length ? data.length : end));
    }
  }

  /// Directory sectors in scan order: every sector of the dir track
  /// except the ID sector and the FAT copies.
  List<D88Sector> _dirSectorList() {
    final skip = {..._fatSectors};
    if (_fatSectors.isNotEmpty) {
      skip.add(_fatSectors.reduce((a, b) => a < b ? a : b) - 1);
    }
    return _trackSectors[_dirTrack]
            ?.where((s) => !skip.contains(s.r))
            .toList() ??
        const [];
  }

  // -- directory ----------------------------------------------------------

  /// Live directory entries (deleted entries skipped). Dir sectors are
  /// scanned in 16-byte slots; missing sectors and junk slots are
  /// skipped, and 0xFF slots are skipped (some dumps park entries past
  /// an early terminator).
  @override
  List<N88Entry> listFiles() {
    final out = <N88Entry>[];
    for (final s in _dirSectorList()) {
      final sec = s.data;
      for (var i = 0; i + entrySize <= sec.length; i += entrySize) {
        final b0 = sec[i];
        if (b0 == 0xff || b0 == 0x00 || !_entryLooksValid(sec, i)) {
          continue;
        }
        out.add(N88Entry(
          name: _dec(sec.sublist(i, i + 6)),
          ext: _dec(sec.sublist(i + 6, i + 9)),
          attr: sec[i + 9],
          cluster: sec[i + 10],
          sector: s,
          slot: i,
        ));
      }
    }
    return out;
  }

  static String _dec(List<int> b) => decodeFileName(b);

  /// Normalizes a host file name into the raw 9-byte N88 key
  /// (name padded to 6, ext padded to 3). Names may be ASCII or
  /// Shift-JIS Japanese; limits are byte counts. Throws on a bad name.
  static Uint8List fileKey(String name) {
    final dot = name.indexOf('.');
    final n = (dot < 0 ? name : name.substring(0, dot)).trim();
    final x = (dot < 0 ? '' : name.substring(dot + 1)).trim();
    final nb = encodeFileName(n);
    final xb = encodeFileName(x);
    if (nb.isEmpty || nb.length > 6 || xb.length > 3) {
      throw ArgumentError('bad N88 file name "$name" (max 6.3 bytes)');
    }
    final key = Uint8List(9);
    key.setAll(0, nb);
    key.fillRange(nb.length, 6, 0x20);
    key.setAll(6, xb);
    key.fillRange(6 + xb.length, 9, 0x20);
    return key;
  }

  /// Suggested disk name ("NAME.EXT") for a host file name.
  static String suggestName(String hostName) {
    final dot = hostName.lastIndexOf('.');
    var n = dot < 0 ? hostName : hostName.substring(0, dot);
    var x = dot < 0 ? '' : hostName.substring(dot + 1);
    n = _fitName(n.toUpperCase(), 6);
    x = _fitName(x.toUpperCase(), 3);
    return x.isEmpty ? n : '$n.$x';
  }

  /// Truncates [s] to [maxBytes] Shift-JIS bytes without splitting a
  /// double-byte character, dropping chars that fail to encode.
  static String _fitName(String s, int maxBytes) {
    final out = StringBuffer();
    var used = 0;
    for (final c in s.characters) {
      Uint8List enc;
      try {
        enc = encodeFileName(c);
      } on ArgumentError {
        continue;
      }
      if (enc.isEmpty || used + enc.length > maxBytes) break;
      out.write(c);
      used += enc.length;
    }
    return out.toString();
  }

  int get freeClusters {
    var n = 0;
    for (var c = 0; c < geometry.clusters; c++) {
      if (_fat[c] == 0xff) n++;
    }
    return n;
  }

  @override
  int get freeBytes =>
      freeClusters * geometry.clusterSectors * sectorSize;

  // -- file data ----------------------------------------------------------

  /// (logical track, 0-based sector position) of cluster [c]. Clusters
  /// are read by position because some dumps use shifted R numbering.
  (int, int) _clusterLoc(int c) {
    if (geometry.clusterSectors >= 16) {
      return (c, 0);
    }
    return (c >> 1, (c & 1) * geometry.clusterSectors);
  }

  /// Walks the cluster chain of an entry and returns the allocated bytes
  /// (all sectors of every cluster in the chain up to the FAT-recorded
  /// sector count of the last cluster).
  Uint8List _allocated(N88Entry e) {
    final out = BytesBuilder();
    var c = e.cluster;
    for (var i = 0; i < geometry.clusters; i++) {
      if (c < 0 || c >= geometry.clusters) break;
      final v = _fat[c];
      final nsec = v >= 0xc0 ? v - 0xc0 : geometry.clusterSectors;
      final (trk, pos) = _clusterLoc(c);
      final secs = _trackSectors[trk];
      if (secs == null) break;
      for (var k = 0; k < nsec; k++) {
        if (pos + k >= secs.length) break;
        out.add(secs[pos + k].data);
      }
      if (v >= 0xc0) break;
      c = v;
    }
    return out.toBytes();
  }

  /// Logical file length: ASCII files end at 0x1A, machine-code files
  /// carry a start/end+1 address header, BASIC binaries end with the
  /// 0x0000 link terminator followed by 0x00 padding.
  static int logicalSize(int attr, Uint8List data) {
    if (attr & attrBin != 0) {
      if (data.length >= 4) {
        final start = data[0] | data[1] << 8;
        final endp1 = data[2] | data[3] << 8;
        final len = endp1 - start;
        if (len >= 0 && 4 + len <= data.length) return 4 + len;
      }
    } else if (attr & attrBas != 0) {
      // BASIC line links are stored as the next line's link-field
      // address normalized so that file offset 0 corresponds to 2 —
      // i.e. the stored value is (next link's file offset + 2).
      var pos = 0;
      while (pos + 2 <= data.length) {
        final link = data[pos] | data[pos + 1] << 8;
        if (link == 0) return pos + 2;
        final next = link - 2;
        if (next <= pos || next + 2 > data.length) break;
        pos = next;
      }
      // Fallback: line-end 0x00 + 0x0000 terminator link.
      for (var i = 0; i + 2 < data.length; i++) {
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0) {
          return i + 3;
        }
      }
    } else {
      final i = data.indexOf(0x1a);
      if (i >= 0) return i + 1;
    }
    return data.length;
  }

  /// Extracted file contents (logically sized).
  @override
  Uint8List readFile(DiskEntry e) {
    final ne = e as N88Entry;
    final raw = _allocated(ne);
    final n = logicalSize(ne.attr, raw);
    return n < raw.length ? raw.sublist(0, n) : raw;
  }

  /// Allocated byte count for display.
  int allocatedSize(DiskEntry e) => _allocated(e as N88Entry).length;

  /// Logical byte count for display.
  @override
  int fileSize(DiskEntry e) {
    final ne = e as N88Entry;
    return logicalSize(ne.attr, _allocated(ne));
  }

  // -- mutation -----------------------------------------------------------

  int _alloc() {
    // Clusters after the directory first, then the earlier ones
    // (same order as the reference tool).
    final lastDir = _dirClusters.last;
    for (var pass = 0; pass < 2; pass++) {
      final from = pass == 0 ? lastDir + 1 : 0;
      final to = pass == 0 ? geometry.clusters : lastDir;
      for (var c = from; c < to; c++) {
        if (_fat[c] == 0xff) return c;
      }
    }
    throw StateError('disk full');
  }

  void _commitFat() {
    if (_fatSectors.isEmpty) {
      throw StateError('no FAT sectors found on directory track');
    }
    for (final r in _fatSectors) {
      final s = _sectorMap[_key(_dirTrack, r)];
      if (s != null) _writeData(s, _fat);
    }
  }

  /// Adds a file. [name] is the N88 name ("NAME.EXT", max 6.3); [attr] is
  /// attrAscii / attrBas / attrBin optionally OR'd with attrProt.
  /// [data] is normalized per type: ASCII gets CRLF + 0x1A via
  /// [asciiData]; machine-code files get the 4-byte header via [binData]
  /// when [addr] is given.
  @override
  void addFile(String name, Uint8List data, int attr, {int? addr}) {
    if (attr & attrBin != 0 && addr != null) {
      data = binData(data, addr);
    } else if (attr & (attrBin | attrBas) == 0) {
      data = asciiData(data);
    }
    _addRaw(name, data, attr);
  }

  void _addRaw(String name, Uint8List data, int attr) {
    final key = fileKey(name);
    // Find a free directory slot; fail if the file already exists.
    D88Sector? slotSector;
    int? slotIndex;
    for (final s in _dirSectorList()) {
      final sec = s.data;
      for (var i = 0; i + entrySize <= sec.length; i += entrySize) {
        final b0 = sec[i];
        var same = true;
        for (var k = 0; k < 9; k++) {
          if (sec[i + k] != key[k]) same = false;
        }
        if (same && b0 != 0x00 && b0 != 0xff) {
          throw StateError('file already exists: $name');
        }
        if (slotSector == null && (b0 == 0x00 || b0 == 0xff)) {
          slotSector = s;
          slotIndex = i;
        }
        if (b0 == 0xff) break;
      }
    }
    if (slotSector == null) throw StateError('directory full');

    final pad = attr & (attrBin | attrBas) != 0 ? 0x00 : 0x1a;
    var body = data;
    if (body.isEmpty) body = Uint8List.fromList([pad]);

    int? first, prev;
    for (var off = 0;
        off < body.length;
        off += geometry.clusterSectors * sectorSize) {
      final end = off + geometry.clusterSectors * sectorSize;
      var chunk =
          body.sublist(off, end > body.length ? body.length : end);
      final c = _alloc();
      final nsec = (chunk.length + sectorSize - 1) ~/ sectorSize;
      if (nsec * sectorSize != chunk.length) {
        final padded = Uint8List(nsec * sectorSize)
          ..fillRange(0, nsec * sectorSize, pad);
        padded.setAll(0, chunk);
        chunk = padded;
      }
      _fat[c] = 0xc0 + nsec;
      final (trk, pos) = _clusterLoc(c);
      _writeRun(trk, pos, chunk);
      if (prev == null) {
        first = c;
      } else {
        _fat[prev] = c;
      }
      prev = c;
    }
    _commitFat();

    final e = Uint8List(entrySize);
    e.setAll(0, key);
    e[9] = attr;
    e[10] = first ?? 0;
    slotSector.data.setAll(slotIndex!, e);
  }

  /// Deletes a file: marks the directory entry deleted and frees its
  /// cluster chain.
  @override
  void deleteFile(DiskEntry e) {
    final ne = e as N88Entry;
    var c = ne.cluster;
    for (var i = 0; i < geometry.clusters; i++) {
      if (c < 0 || c >= geometry.clusters) break;
      final v = _fat[c];
      _fat[c] = 0xff;
      if (v >= 0xc0) break;
      c = v;
    }
    _commitFat();
    ne.sector.data[ne.slot] = 0x00;
  }

  // -- host file helpers ---------------------------------------------------

  /// Wraps machine-language data with the 4-byte load-address header
  /// N88 expects (start, end+1 little-endian).
  static Uint8List binData(Uint8List data, int loadAddress) {
    final out = Uint8List(data.length + 4);
    out[0] = loadAddress & 0xff;
    out[1] = (loadAddress >> 8) & 0xff;
    final endp1 = (loadAddress + data.length) & 0xffff;
    out[2] = endp1 & 0xff;
    out[3] = (endp1 >> 8) & 0xff;
    out.setAll(4, data);
    return out;
  }

  /// Normalizes a text file for the disk: LF/CR -> CRLF, ensures the
  /// trailing 0x1A EOF marker.
  static Uint8List asciiData(Uint8List data) {
    final out = BytesBuilder();
    for (var i = 0; i < data.length; i++) {
      final b = data[i];
      if (b == 0x0d) {
        if (i + 1 < data.length && data[i + 1] == 0x0a) i++;
        out.addByte(0x0d);
        out.addByte(0x0a);
      } else if (b == 0x0a) {
        out.addByte(0x0d);
        out.addByte(0x0a);
      } else {
        out.addByte(b);
      }
    }
    var bytes = out.toBytes();
    if (bytes.isEmpty || bytes.last != 0x1a) {
      bytes = Uint8List.fromList(bytes.toList()..add(0x1a));
    }
    return bytes;
  }
}

class N88Entry extends DiskEntry {
  N88Entry({
    required this.name,
    required this.ext,
    required this.attr,
    required this.cluster,
    required this.sector,
    required this.slot,
  });

  final String name;
  final String ext;
  final int attr;
  @override
  final int cluster;

  /// The directory sector holding this entry and the entry's byte
  /// offset within it.
  final D88Sector sector;
  final int slot;

  @override
  String get displayName => ext.isEmpty ? name : '$name.$ext';

  @override
  String get typeName {
    final t = attr & N88FileSystem.attrBin != 0
        ? 'BIN'
        : attr & N88FileSystem.attrBas != 0
            ? 'BAS'
            : 'ASC';
    return attr & N88FileSystem.attrProt != 0 ? '$t+P' : t;
  }

  @override
  bool get isDirectory => false;
}
