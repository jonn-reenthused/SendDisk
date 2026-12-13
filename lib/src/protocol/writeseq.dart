import 'dart:typed_data';

/// Outgoing sector descriptor for write-sequence building
/// (xdisk.cpp's IDR struct).
class WIdrSector {
  int c = 0, h = 0, r = 0, n = 0;

  /// Wire density: 0x40 = MFM, 0 = FM (inverse of the D88 convention).
  int density = 0;
  int status = 0;
  int deleted = 0;
  Uint8List data = Uint8List(0);
  int get length => data.length;
}

/// Builds a WriteTrack data payload (xdisk.cpp MakeWriteSeq/MakeNormalID/
/// MakeMixLengthID/CalcMixLengthCondition).
///
/// Output is a series of processing blocks:
///   WRITE ID  : 1|density, LE, NS, GAP3, D, then NS x {C,H,R,N}
///   WRITE DATA: 2|density|(deleted<<7), C,H,R,N, len.w, data
///   terminator: 0
class WriteSeq {
  /// [media]: 0=2D, 1=2DD, 3=2HD (TransDisk media numbering).
  static List<int> build(int media, List<WIdrSector> idr,
      {void Function(String)? log}) {
    if (idr.isEmpty) {
      return [0x41, (media & 2) != 0 ? 7 : 6, 1, 6, 0x4e, 0];
    }

    var le = -1;
    var mlen = false;
    for (final s in idr) {
      if (s.status == 0) {
        if (le != -1 && le != s.n) {
          mlen = true;
        } else {
          le = s.n;
        }
      }
    }

    final dest = <int>[];
    if (mlen) {
      var tracksize = ((media & 2) != 0 ? 10416 : 6250) - 50;
      if (idr[0].density == 0) tracksize >>= 1;
      final cond = _calcMixLengthCondition(idr, tracksize);
      if (cond == null) {
        log?.call('[TOO DIFFICULT!]');
      }
      _makeMixLengthID(
          dest, idr, cond?.le ?? (le < 0 ? 0 : le), cond?.gap ?? 0, log);
    } else {
      _makeNormalID(media, dest, idr, le, log);
    }

    for (final s in idr) {
      if (s.status != 0) continue;
      dest.add(2 | s.density | (s.deleted != 0 ? 0x80 : 0));
      dest.add(s.c);
      dest.add(s.h);
      dest.add(s.r);
      dest.add(s.n);
      dest.add(s.length & 0xff);
      dest.add((s.length >> 8) & 0xff);
      dest.addAll(s.data);
    }
    dest.add(0);
    return dest;
  }

  static void _makeNormalID(
      int media, List<int> dest, List<WIdrSector> idr, int le,
      void Function(String)? log) {
    final nsec = idr.length;
    if (le < 0) le = 0;
    le = le > 8 ? 8 : le;
    int gap3;
    var tracksize = (media & 2) != 0 ? 10416 : 6250;

    if (idr[0].density == 0) {
      tracksize >>= 1;
      gap3 = (tracksize - 137 - nsec * ((0x80 << le) + 32)) ~/ nsec;
      if (gap3 < 12) {
        gap3 = (tracksize - 73 - nsec * ((0x80 << le) + 32)) ~/ nsec;
      }
      if (gap3 < 8) {
        gap3 = (tracksize - 32 - nsec * ((0x80 << le) + 32)) ~/ nsec;
      }
    } else {
      gap3 = (tracksize - 274 - nsec * ((0x80 << le) + 62)) ~/ nsec;
      if (gap3 < 24) {
        gap3 = (tracksize - 146 - nsec * ((0x80 << le) + 62)) ~/ nsec;
      }
      if (gap3 < 16) {
        gap3 = (tracksize - 64 - nsec * ((0x80 << le) + 62)) ~/ nsec;
      }
    }

    dest.add(1 | idr[0].density); // WRITE ID
    dest.add(le);
    dest.add(nsec);
    dest.add(gap3 & 0xff);
    dest.add(0);
    for (final s in idr) {
      dest.addAll([s.c, s.h, s.r, s.n]);
    }
    log?.call(' (N:$le Gap3:${gap3.toRadixString(16)}h)');
  }

  static void _makeMixLengthID(List<int> dest, List<WIdrSector> idr, int le,
      int gap, void Function(String)? log) {
    final nsec = idr.length;
    dest.add(1 | idr[0].density); // WRITE ID
    dest.add(le);
    final psec = dest.length;
    dest.add(0); // placeholder for sector count
    dest.add(gap & 0xff);
    dest.add(0x4e);
    log?.call(' (N:$le Gap3:${gap.toRadixString(16)}h[Mixed])');

    final misc = idr[0].density != 0 ? 64 : 34;
    final sos = (0x80 << le) + 0x3e + gap;
    var ws = 0;
    var p = 0;
    for (var s = 0; s < nsec; s++) {
      if (p < idr.length && idr[p].status == 0) {
        var size = sos - ((0x80 << idr[p].n) + misc);
        dest.addAll([idr[p].c, idr[p].h, idr[p].r, idr[p].n]);
        p++;
        ws++;
        if (s < nsec - 1 && size < 0) {
          while (size < 0) {
            dest.addAll([0, 0, 0, 0]);
            size += sos;
            ws++;
          }
        }
      }
    }
    dest[psec] = ws;
  }

  /// Finds a (le, gap3) that fits all sectors of a mixed-length track;
  /// null when nothing fits (xdisk.cpp CalcMixLengthCondition).
  static ({int le, int gap})? _calcMixLengthCondition(
      List<WIdrSector> idr, int tracksize) {
    final misc = idr[0].density != 0 ? 62 : 33;
    var max = 0;
    int? mle, mgap;
    for (var le = 0; le <= 3; le++) {
      for (var gap3 = 2; gap3 < 256; gap3++) {
        var sgap = 9999;
        final sos = (0x80 << le) + misc + gap3;
        var bytes = 0;
        var ns = 0;
        for (final i in idr) {
          if (i.status == 0) {
            var size = -((0x80 << i.n) + misc + 2);
            while (size < 0) {
              size += sos;
              bytes += sos;
              ns++;
            }
            if (sgap >= size) sgap = size;
          }
        }
        if (bytes < tracksize && ns < 64) {
          if (max < sgap) {
            max = sgap;
            mle = le;
            mgap = gap3;
          }
        }
      }
    }
    if (mle == null) return null;
    return (le: mle, gap: mgap!);
  }
}
