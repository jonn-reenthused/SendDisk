import 'dart:typed_data';

import 'package:charset/charset.dart';

import '../protocol/d88.dart';

/// Decodes a fixed-width on-disk filename field. Filenames on Japanese
/// machines are Shift-JIS (CP932): JIS X 0201 single bytes (half-width
/// kana in 0xA1-0xDF) plus double-byte kanji.
String decodeFileName(List<int> b) {
  try {
    return const ShiftJISCodec(allowMalformed: true)
        .decode(b)
        .replaceAll(RegExp(r'[\x00-\x1f]'), '?')
        .trimRight();
  } catch (_) {
    // The charset decoder crashes on some malformed sequences
    // (e.g. a lead byte in the last slot) — fall back per byte.
    return String.fromCharCodes(b.map((c) => c < 0x20 ? 0x3f : c))
        .trimRight();
  }
}

/// Encodes a host filename to Shift-JIS bytes, throwing when a char is
/// not representable. Result may exceed [maxBytes] — the caller checks.
Uint8List encodeFileName(String s) {
  final out = Uint8List.fromList(shiftJis.encode(s));
  // Control bytes and 0xFF (the encoder's unrepresentable-char marker)
  // are rejected.
  for (final c in out) {
    if (c < 0x20 || c == 0xff) {
      throw ArgumentError('bad character in file name "$s"');
    }
  }
  return out;
}

/// A browsable directory entry on a disk image.
abstract class DiskEntry {
  /// Name shown in the listing ("NAME.EXT").
  String get displayName;

  /// Short type label ("ASC", "BIN", "DIR", ...).
  String get typeName;

  /// First cluster of the file (informational).
  int get cluster;

  bool get isDirectory;
}

/// Common interface implemented by each supported disk filesystem.
abstract class DiskFS {
  /// The image this filesystem is bound to (modified in place).
  D88Image get image;

  /// Human-readable filesystem name, e.g. "N88-DISK BASIC (2D)".
  String get fsName;

  /// Whether adding files takes an N88 type selector
  /// (ASCII / BASIC / machine code). FAT12 stores raw bytes.
  bool get typedWrites => false;

  List<DiskEntry> listFiles();

  /// Free space in bytes (approximate).
  int get freeBytes;

  /// Total filesystem capacity in bytes.
  int get totalBytes;

  /// Extracted file contents.
  Uint8List readFile(DiskEntry e);

  /// Logical byte count for display.
  int fileSize(DiskEntry e);

  /// Adds a file. [type] is an N88 attr when [typedWrites] is true,
  /// otherwise it is ignored and [data] is stored as-is.
  void addFile(String name, Uint8List data, int type, {int? addr});

  void deleteFile(DiskEntry e);

  /// Enters a subdirectory (entries with isDirectory). Returns null when
  /// the filesystem is flat or the entry is not a directory.
  DiskFS? enterDirectory(DiskEntry e) => null;

  /// Parent directory view, or null when at the root.
  DiskFS? parentDirectory() => null;
}
