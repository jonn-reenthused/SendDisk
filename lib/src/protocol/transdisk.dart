import 'dart:io';
import 'dart:typed_data';

import 'byte_io.dart';
import 'd88.dart';
import 'writeseq.dart';
import 'xcomm.dart';

typedef LogFn = void Function(String message);
typedef ProgressFn = void Function(int done, int total);

/// Ask the user to confirm an action (e.g. insert a disk).
/// Returns true to continue, false to abort the transfer.
typedef PromptFn = Future<bool> Function(String message);

/// Thrown when the user aborts a transfer at a prompt.
class TransferAborted implements Exception {
  @override
  String toString() => 'transfer aborted by user';
}

class TransferException implements Exception {
  TransferException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Wire-format ID record (xdisk.cpp XD2IDR) after delta decompression.
class _Idr {
  int r = 0, len = 0, off = 0;
  int c = 0, h = 0, n = 0, density = 0;
  int st0 = 0, st1 = 0, st2 = 0;
}

/// TransDisk 2.07 host command layer — port of xdisk.cpp's TransDisk2.
class TransDisk {
  TransDisk(
    this.io, {
    this.verbose = false,
    this.log,
    this.prompt,
    this.progress,
  }) : comm = XComm(io, verbose: verbose, log: log);

  final ByteIo io;
  final bool verbose;
  final LogFn? log;
  final PromptFn? prompt;
  final ProgressFn? progress;
  final XComm comm;

  int media = 0;
  bool burst = false;

  SystemInfo get sysInfo => comm.sysInfo!;

  void _log(String msg) => log?.call(msg);

  void connect({required int baud, bool fastRecv = true}) {
    comm.connect(baudRate: baud);
    burst = (sysInfo.hasVariableRate && baud == 19200) ? fastRecv : false;
  }

  /// Cmd 0x06 — tell xdisk88 to quit.
  void quit() {
    comm.sendPacket([0x06], cmd: true);
  }

  // ------------------------------------------------------------------
  //  Receive disk image (cmd 3/4/5) -> D88 bytes
  // ------------------------------------------------------------------
  Future<Uint8List> receiveDisk({required int drive, required int media}) async {
    if (!sysInfo.is2HD) {
      if (media == 1 || media == 3) {
        _log('This 88 can only read 2D disks.');
        throw TransferAborted();
      }
      media = 0;
    }

    while (true) {
      // SET DRIVE
      comm.sendPacket([2, drive, media >= 0 && media <= 3 ? media : 0xff],
          cmd: true);
      final buf = Uint8List(1);
      comm.recvPacket(buf);
      media = buf[0];
      if (verbose) _log('media = $media');
      if (media == 0xff) {
        throw TransferException('Unable to determine disk type.');
      }
      if (media < 4) break;
      if (media != 0xfe) {
        throw TransferException(
            'An error occurred regarding a disk operation.');
      }
      final go = await prompt?.call(
              'Please insert the disk into drive ${drive + 1} of the PC-88.') ??
          false;
      if (!go) throw TransferAborted();
    }

    final ntracks = (media & 1) != 0 ? 164 : 84;
    const types = ['2D', '2DD', '???', '2HD'];
    _log('Disk type is ${types[media]}.');

    // D88 header + body assembly
    final header = Uint8List(D88.headerSize);
    final hbd = ByteData.view(header.buffer);
    header.setRange(0, 17, _titleBytes('made by xdisk2'));
    hbd.setUint8(
        27, media == 3 ? D88.type2HD : media == 1 ? D88.type2DD : D88.type2D);
    hbd.setUint32(28, D88.inProgressMagic, Endian.little);

    final body = BytesBuilder();

    // ReadTrack(0)
    comm.sendPacket([3, 0], cmd: true);
    comm.recvPacket(Uint8List(1));

    for (var tr = 0; tr < ntracks; tr++) {
      final isLast = tr == ntracks - 1;
      hbd.setUint32(32 + tr * 4, D88.headerSize + body.length, Endian.little);
      final len = await _receiveTrack(!isLast, tr, body);
      if (len == 0) {
        hbd.setUint32(32 + tr * 4, 0, Endian.little);
      }
      progress?.call(tr + 1, ntracks);
    }

    hbd.setUint32(28, D88.headerSize + body.length, Endian.little);
    comm.sendPacket([0x00], cmd: true);

    return (BytesBuilder()
          ..add(header)
          ..add(body.toBytes()))
        .toBytes();
  }

  /// Receives one track into [body]; returns bytes written (0 = unformatted).
  Future<int> _receiveTrack(bool readnext, int track, BytesBuilder body) async {
    final buf = Uint8List(0x4000);
    _log('Track ${track.toString().padLeft(3)}:');

    comm.sendPacket(
        [readnext ? 5 : 4, readnext ? track + 1 : (burst ? 1 : 0), burst ? 1 : 0],
        cmd: true);
    comm.recvPacket(buf, burst: burst);

    final nsecs = buf[0];
    if (nsecs == 0) {
      _log(' unformatted.');
      return 0;
    }
    _log(' $nsecs sectors.');

    final idrs = _idrDecompress(buf, 1, nsecs, track);
    final sectBase = 1 + nsecs * 12;

    var written = 0;
    for (var i = 0; i < nsecs; i++) {
      final idr = idrs[i];
      if (verbose) {
        _log('${idr.density != 0 ? 'MFM' : 'FM'} '
            '${_h2(idr.c)} ${_h2(idr.h)} ${_h2(idr.r)} ${_h2(idr.n)}  '
            '${_h2(idr.st0)} ${_h4(idr.off)} ${_h4(idr.len)}');
      }

      var status = 0;
      var shLen = idr.len;
      if ((idr.st0 & 0xc0) == 0x40) {
        if ((idr.st1 & 0x20) != 0) {
          if ((idr.st2 & 0x20) != 0) {
            if (verbose) _log(' err:DATA CRC');
            status = 0xb0;
          } else {
            if (verbose) _log(' err:ID CRC');
            status = 0xa0;
            shLen = 0;
          }
        } else {
          if ((idr.st2 & 1) != 0) {
            status = 0xf0;
            shLen = 0;
            if (verbose) _log(' err:MAM');
          }
        }
      }

      final sh = Uint8List(D88.sectorHeaderSize);
      final sb = ByteData.view(sh.buffer);
      sh[0] = idr.c;
      sh[1] = idr.h;
      sh[2] = idr.r;
      sh[3] = idr.n;
      sb.setUint16(4, nsecs, Endian.little);
      sh[6] = idr.density ^ 0x40;
      sh[7] = (idr.st2 & 0x40) != 0 ? 0x10 : 0;
      sh[8] = status;
      sb.setUint16(14, shLen, Endian.little);
      body.add(sh);
      body.add(Uint8List.sublistView(
          buf, sectBase + idr.off, sectBase + idr.off + idr.len));
      written += D88.sectorHeaderSize + idr.len;
    }
    return written;
  }

  /// Decompresses the delta-encoded ID records of a track packet
  /// (xdisk.cpp IDDecompress).
  List<_Idr> _idrDecompress(Uint8List buf, int base, int nsecs, int track) {
    var prev = _Idr()
      ..c = (track >> 1) & 0xff
      ..h = track & 1
      ..n = 1
      ..density = 0x40;

    final list = <_Idr>[];
    var p = base;
    for (var i = 0; i < nsecs; i++) {
      final idr = _Idr()
        ..r = buf[p]
        ..len = buf[p + 1] | (buf[p + 2] << 8)
        ..off = buf[p + 3] | (buf[p + 4] << 8)
        ..c = buf[p + 5]
        ..h = buf[p + 6]
        ..n = buf[p + 7]
        ..density = buf[p + 8]
        ..st0 = buf[p + 9]
        ..st1 = buf[p + 10]
        ..st2 = buf[p + 11];
      p += 12;

      idr.r = (prev.r + 1 - idr.r) & 0xff;
      idr.c = (prev.c + idr.c) & 0xff;
      idr.h = (prev.h + idr.h) & 0xff;
      idr.n = (prev.n + idr.n) & 0xff;
      idr.density = (prev.density + idr.density) & 0xff;
      idr.st0 = (prev.st0 + idr.st0) & 0xff;
      idr.st1 = (prev.st1 + idr.st1) & 0xff;
      idr.st2 = (prev.st2 + idr.st2) & 0xff;

      final ss = idr.n < 7 ? (0x80 << idr.n) : 0x100;
      idr.len = (idr.len + ss) & 0xffff;
      idr.off = (i != 0 ? prev.off + ss - idr.off : -idr.off) & 0xffff;

      list.add(idr);
      prev = idr;
    }
    return list;
  }

  // ------------------------------------------------------------------
  //  Receive ROM data (cmd 7) -> files in [outDir]
  // ------------------------------------------------------------------
  Future<List<String>> receiveRom(String outDir) async {
    const rominfo = [
      ('kanji1.rom', 0x00, 0x20),
      ('kanji2.rom', 0x20, 0x20),
      ('n88.rom', 0x40, 0x08),
      ('n80.rom', 0x48, 0x08),
      ('n88_0.rom', 0x50, 0x02),
      ('n88_1.rom', 0x52, 0x02),
      ('n88_2.rom', 0x54, 0x02),
      ('n88_3.rom', 0x56, 0x02),
      ('disk.rom', 0x58, 0x02),
      ('cdbios.rom', 0x60, 0x10),
      ('jisyo.rom', 0x70, 0x80),
    ];

    var bitmap = 0x1fc;
    var nblks = 0x1a;
    final romtype = sysInfo.romtype;
    if ((romtype & 1) != 0) {
      bitmap |= 0x001;
      nblks += 0x20;
    }
    if ((romtype & 2) != 0) {
      bitmap |= 0x002;
      nblks += 0x20;
    }
    if ((romtype & 4) != 0) {
      bitmap |= 0x400;
      nblks += 0x10;
    }
    if ((romtype & 8) != 0) {
      bitmap |= 0x200;
      nblks += 0x80;
    }

    final written = <String>[];
    final buf = Uint8List(0x1000);
    var n = 0;
    for (var j = 0; j < rominfo.length; j++) {
      if ((bitmap & (1 << j)) == 0) continue;
      final (name, index, blocks) = rominfo[j];
      final path = '$outDir/$name';
      final file = File(path).openSync(mode: FileMode.write);
      try {
        for (var i = 0; i < blocks; i++) {
          _log('Receiving ROM data (${++n}/$nblks)');
          progress?.call(n, nblks);

          comm.sendPacket([0x07, index + i, burst ? 1 : 0], cmd: true);
          comm.recvPacket(buf, burst: burst);

          // 2D machines have an 800h-byte DISK ROM
          if (j == 8 && sysInfo.fddtype == 0) {
            file.writeFromSync(buf, 0, 0x800);
            break;
          }
          file.writeFromSync(buf, 0, 0x1000);
        }
        written.add(path);
      } finally {
        file.closeSync();
      }
    }

    comm.sendPacket([0x00], cmd: true);
    return written;
  }

  // ------------------------------------------------------------------
  //  Send disk image (cmd 2/9) from D88 bytes
  // ------------------------------------------------------------------
  Future<void> sendDisk({required int drive, required D88Image image}) async {
    const types = ['2D', '2DD', '???', '2HD'];
    media = image.media;

    _log('Writing [${image.title}] (${types[media]})...');
    if (!sysInfo.is2HD && media != 0) {
      throw TransferException(
          'This model cannot write back the disk image of ${types[media]}.');
    }

    while (true) {
      final go = await prompt?.call(
              'Please insert a new disk into drive ${drive + 1} on the PC-88.') ??
          true;
      if (!go) throw TransferAborted();

      // SET DRIVE (bit7: check write-ability)
      comm.sendPacket([2, drive, media | 0x80], cmd: true);
      final buf = Uint8List(1);
      comm.recvPacket(buf);
      if (verbose) _log('media = ${buf[0]}');
      if (buf[0] < 4) break;
      if (buf[0] == 0xf9) {
        throw TransferException('Disk is write protected.');
      }
      if (buf[0] != 0xfe) {
        throw TransferException(
            'An error occurred regarding a disk operation.');
      }
    }

    final ntracks = (media & 1) != 0 ? 164 : 84;

    for (var tr = 0; tr < ntracks; tr++) {
      _log('Track ${tr.toString().padLeft(3)}:');
      final track = image.tracks[tr];
      final idrs = <WIdrSector>[];

      var buffre = 0x3000;
      for (final s in track.sectors) {
        final length = s.length > buffre ? buffre : s.length;
        idrs.add(WIdrSector()
          ..c = s.c
          ..h = s.h
          ..r = s.r
          ..n = s.n
          ..density = s.density ^ 0x40
          ..data = Uint8List.sublistView(s.data, 0, length)
          ..deleted = s.deleted
          ..status = s.status);
        buffre -= length;
      }
      if (idrs.isEmpty) {
        _log(' unformatted');
      } else {
        _log(' ${idrs.length} sectors');
      }

      final seq = WriteSeq.build(media, idrs, log: log);

      comm.sendPacket([9, tr, seq.length & 0xff, (seq.length >> 8) & 0xff],
          cmd: true);
      comm.sendPacket(seq, data: true);
      comm.recvPacket(Uint8List(1));
      _log('.');
      progress?.call(tr + 1, ntracks);
    }

    comm.sendPacket([0x00], cmd: true);
  }

  // ------------------------------------------------------------------
  //  Write-sequence generation -> writeseq.dart (WriteSeq)
  // ------------------------------------------------------------------

  // ------------------------------------------------------------------
  //  Loader transfer: raw file streaming (main.cpp 'b' mode)
  // ------------------------------------------------------------------
  Future<void> sendLoader(Uint8List data) async {
    var sent = 0;
    while (sent < data.length) {
      final end = (sent + 512 < data.length) ? sent + 512 : data.length;
      io.write(Uint8List.sublistView(data, sent, end));
      sent = end;
      progress?.call(sent, data.length);
      // Small pacing delay so the 8-bit side can keep up between chunks.
      await Future.delayed(const Duration(milliseconds: 5));
    }
  }

  // ------------------------------------------------------------------

  static Uint8List _titleBytes(String title) {
    final out = Uint8List(17);
    final codes = title.codeUnits;
    for (var i = 0; i < 17 && i < codes.length; i++) {
      out[i] = codes[i] & 0xff;
    }
    return out;
  }

  static String _h2(int v) => v.toRadixString(16).padLeft(2, '0');
  static String _h4(int v) => v.toRadixString(16).padLeft(4, '0');
}
