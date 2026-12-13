import 'dart:typed_data';

/// D88 disk image format (PC-8801 emulator disk image).
///
/// Layout (xdisk.h ImageHeader / SectorHeader):
///   +0   title[17] + reserved[9] + readonly + disktype + disksize(u32) +
///        trackptr[164](u32)  = 688 bytes
///   then per track: sh.sectors x (16-byte sector header + data)
class D88 {
  static const int headerSize = 688;
  static const int numTracks = 164;
  static const int sectorHeaderSize = 16;

  static const int type2D = 0x00;
  static const int type2DD = 0x10;
  static const int type2HD = 0x20;

  /// Filled into disksize while an image is still being written
  /// (xdisk.cpp uses 0xdeadd13c as an "in progress" magic).
  static const int inProgressMagic = 0xdeadd13c;
}

class D88Sector {
  int c = 0, h = 0, r = 0, n = 0;

  /// Total sectors on the track (repeated in every sector header).
  int sectors = 0;

  /// 0x00 = MFM, 0x40 = FM (D88 file convention).
  int density = 0;
  int deleted = 0;
  int status = 0;
  int length = 0;
  Uint8List data = Uint8List(0);
}

class D88Track {
  final List<D88Sector> sectors = [];
  bool get isUnformatted => sectors.isEmpty;
}

class D88ImageInfo {
  D88ImageInfo(this.index, this.offset, this.title, this.size);
  final int index;
  final int offset;
  final String title;
  final int size;
}

class D88Image {
  D88Image();

  String title = '';
  int readonly = 0;
  int disktype = 0;
  final List<D88Track> tracks =
      List.generate(D88.numTracks, (_) => D88Track());

  int get media => disktype == D88.type2HD
      ? 3
      : disktype == D88.type2DD
          ? 1
          : 0;

  int get numTracks => media & 1 != 0 ? 164 : 84;

  /// Parses one image starting at [offset] in [bytes].
  factory D88Image.parse(Uint8List bytes, [int offset = 0]) {
    if (bytes.length - offset < D88.headerSize) {
      throw const FormatException('D88 image too short for header');
    }
    final bd = ByteData.sublistView(bytes);
    final img = D88Image();
    img.title = _readTitle(bytes, offset);
    img.readonly = bytes[offset + 26];
    img.disktype = bytes[offset + 27];
    // disksize at +28

    // CheckHeader (xdisk.cpp): if any track pointer points inside the
    // header, the image is corrupt/legacy — zero everything from the
    // lowest such offset to the end of the header.
    var trackstart = D88.headerSize;
    for (var t = 0; t < 84; t++) {
      final ptr = bd.getUint32(offset + 32 + t * 4, Endian.little);
      if (ptr != 0 && ptr < trackstart) trackstart = ptr;
    }
    var firstClearedTrack = D88.numTracks;
    if (trackstart < D88.headerSize) {
      if (trackstart <= 26) img.readonly = 0;
      if (trackstart <= 27) img.disktype = 0;
      firstClearedTrack =
          trackstart <= 32 ? 0 : (trackstart - 32) ~/ 4;
    }

    for (var t = 0; t < D88.numTracks; t++) {
      if (t >= firstClearedTrack) break;
      final ptr = bd.getUint32(offset + 32 + t * 4, Endian.little);
      if (ptr == 0) continue;
      final base = offset + ptr;
      // Read sector headers until sh.sectors count is satisfied.
      var pos = base;
      final track = img.tracks[t];
      var expected = -1;
      while (expected < 0 || track.sectors.length < expected) {
        // Truncated/corrupt dumps can run out of bytes mid-track.
        if (pos + D88.sectorHeaderSize > bytes.length) break;
        final s = D88Sector();
        s.c = bytes[pos];
        s.h = bytes[pos + 1];
        s.r = bytes[pos + 2];
        s.n = bytes[pos + 3];
        s.sectors = bd.getUint16(pos + 4, Endian.little);
        s.density = bytes[pos + 6];
        s.deleted = bytes[pos + 7];
        s.status = bytes[pos + 8];
        s.length = bd.getUint16(pos + 14, Endian.little);
        pos += D88.sectorHeaderSize;
        expected = s.sectors;
        // Data follows the header; sh.length covers the bytes that
        // follow. Clamp to the file's remaining bytes.
        if (pos + s.length > bytes.length) {
          s.length = bytes.length - pos;
        }
        s.data =
            Uint8List.sublistView(bytes, pos, pos + s.length);
        pos += s.length;
        track.sectors.add(s);
        if (track.sectors.length > 256) break; // corrupt image guard
      }
    }
    return img;
  }

  /// Serializes to D88 file bytes.
  Uint8List write() {
    final header = Uint8List(D88.headerSize);
    final bd = ByteData.view(header.buffer);
    final body = BytesBuilder();
    for (var t = 0; t < D88.numTracks; t++) {
      final track = tracks[t];
      if (track.isUnformatted) continue;
      bd.setUint32(
          32 + t * 4, D88.headerSize + body.length, Endian.little);
      for (final s in track.sectors) {
        final sh = Uint8List(D88.sectorHeaderSize);
        final sb = ByteData.view(sh.buffer);
        sh[0] = s.c;
        sh[1] = s.h;
        sh[2] = s.r;
        sh[3] = s.n;
        sb.setUint16(4, s.sectors, Endian.little);
        sh[6] = s.density;
        sh[7] = s.deleted;
        sh[8] = s.status;
        sb.setUint16(14, s.length, Endian.little);
        body.add(sh);
        body.add(s.data);
      }
    }
    header.setRange(0, 17, _writeTitle(title));
    header[26] = readonly;
    header[27] = disktype;
    bd.setUint32(28, D88.headerSize + body.length, Endian.little);
    return (BytesBuilder()
          ..add(header)
          ..add(body.toBytes()))
        .toBytes();
  }

  /// Enumerates the images inside a (possibly multi-image) D88 file.
  /// Mirrors D88Seek in main.cpp.
  static List<D88ImageInfo> listImages(Uint8List fileBytes) {
    final images = <D88ImageInfo>[];
    var pos = 0;
    var index = 1;
    while (pos + D88.headerSize <= fileBytes.length) {
      final bd = ByteData.sublistView(fileBytes);
      final size = bd.getUint32(pos + 0x1c, Endian.little);
      if (size == D88.inProgressMagic || size == 0 || size > 4 * 1024 * 1024) {
        break;
      }
      images.add(D88ImageInfo(index, pos, _readTitle(fileBytes, pos), size));
      pos += size;
      index++;
    }
    return images;
  }

  /// Returns the byte offset of image [index] (1-based), or -1 (D88Seek).
  static int imageOffset(Uint8List fileBytes, int index) {
    for (final info in listImages(fileBytes)) {
      if (info.index == index) return info.offset;
    }
    return -1;
  }

  static String _readTitle(Uint8List bytes, int offset) {
    var end = offset;
    final limit = offset + 17;
    while (end < limit && bytes[end] != 0) {
      end++;
    }
    return String.fromCharCodes(bytes, offset, end).trimRight();
  }

  static Uint8List _writeTitle(String title) {
    final out = Uint8List(17);
    final codes = title.codeUnits;
    for (var i = 0; i < 17 && i < codes.length; i++) {
      out[i] = codes[i] & 0xff;
    }
    return out;
  }
}
