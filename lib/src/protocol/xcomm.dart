import 'dart:typed_data';

import 'byte_io.dart';
import 'crc16.dart';
import 'lz77.dart';
import 'seven_bit.dart';

/// Error codes from xcom.cpp.
class XcommError {
  static const int sOk = 0;
  static const int ePort = -1;
  static const int eConnect = -2;
  static const int eVersion = -3;
  static const int eProtocol = -4;
  static const int eCrc = -5;
  static const int eCompression = -6;

  static String describe(int code) => switch (code) {
        ePort => 'port open failed',
        eConnect => 'communication error',
        eVersion => 'version mismatch',
        eProtocol => 'protocol error',
        eCrc => 'CRC error',
        eCompression => 'decompression error',
        _ => 'error $code',
      };
}

class XcommException implements Exception {
  XcommException(this.code, [this.detail]);
  final int code;
  final String? detail;

  @override
  String toString() =>
      'XcommException(${XcommError.describe(code)}${detail != null ? ': $detail' : ''})';
}

/// Reply to the SendXDISKState (0x01) command.
class SystemInfo {
  SystemInfo(this.verh, this.verl, this.fddtype, this.romtype, this.siotype);

  final int verh;
  final int verl;
  final int fddtype;
  final int romtype;
  final int siotype;

  bool get is2HD => fddtype != 0;
  bool get hasKanji1 => (romtype & 1) != 0;
  bool get hasKanji2 => (romtype & 2) != 0;
  bool get hasJisyo => (romtype & 4) != 0;
  bool get hasCdBios => (romtype & 8) != 0;
  bool get hasVariableRate => siotype != 0;

  String get version => '$verh.${verl.toString().padLeft(2, '0')}';
}

/// Packet layer of the TransDisk 2.0 protocol.
///
/// Port of XComm2 (xcom.cpp, cisc 2000). Wire format:
///   header '!' = command packet (PC->88), '%' = ACK (88->PC),
///   '#' = raw data packet, '$' = compressed data packet.
///   Packet body is 8->7 bit packed (chars 0x40-0xBF):
///   +0.w index, +2.w length, data, +?.w CRC-16/CCITT.
class XComm {
  XComm(this.io, {this.verbose = false, this.log});

  final ByteIo io;
  final bool verbose;
  final void Function(String message)? log;

  static const int minVersionL = 7; // xdisk88 >= 2.07

  int baud = 9600;
  int index = 0;
  int _unc = -1;
  bool connected = false;
  SystemInfo? sysInfo;

  final _crc = Crc16();
  final _enc = SevenBitEncoder();
  final _dec = SevenBitDecoder();
  final _lz = Lz77();

  // -- connection ----------------------------------------------------------

  void connect({required int baudRate}) {
    disconnect();
    baud = baudRate;

    sendPacket(Uint8List.fromList(const [0x01]), cmd: true);
    final buf = Uint8List(5);
    recvPacket(buf);

    final si =
        SystemInfo(buf[0], buf[1], buf[2], buf[3], buf[4]);
    if (si.verh != 2 || si.verl < minVersionL) {
      disconnect();
      throw XcommException(XcommError.eVersion,
          'xdisk88 is ${si.version}, need 2.${minVersionL.toString().padLeft(2, '0')}+');
    }
    sysInfo = si;
    connected = true;

    log?.call('xdisk88: version is ${si.version}');
    log?.call('pc88 has ${si.is2HD ? '2HD' : '2D'} drive(s).');
    log?.call('rom bitmap is ${si.romtype.toRadixString(16).padLeft(2, '0')} '
        '(Kanji 1:${si.hasKanji1 ? 1 : 0}, Kanji 2:${si.hasKanji2 ? 1 : 0}, '
        'Jisho:${si.hasJisyo ? 1 : 0}, CD:${si.hasCdBios ? 1 : 0})');
    log?.call(
        'pc88 has ${si.hasVariableRate ? 'variable' : 'fixed'}-rate serial port.');
  }

  void disconnect() {
    connected = false;
  }

  // -- packets -------------------------------------------------------------

  /// Sends [buffer] as a packet. [cmd] packets increment the index and wait
  /// for an ACK. [data] requests LZ77 compression (used when smaller).
  /// Retries command packets up to 3 times (xcom.cpp SendPacket).
  void sendPacket(List<int> buffer, {bool cmd = false, bool data = false}) {
    var payload = buffer;
    var compressed = data;

    if (data) {
      final dataCrc = Crc16();
      for (final b in buffer) {
        dataCrc.update(b);
      }
      final tmp = Uint8List(0x4000);
      var cl = _lz.encode(Uint8List.fromList(buffer), tmp);
      tmp[cl] = dataCrc.value & 0xff;
      tmp[cl + 1] = (dataCrc.value >> 8) & 0xff;
      cl += 2;
      if (verbose) {
        log?.call(' (${buffer.length} -> $cl, '
            '${(cl * 100 / buffer.length).round()}%)');
      }
      if (cl < buffer.length) {
        payload = tmp.sublist(0, cl);
      } else {
        compressed = false;
      }
    }

    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        io.write([cmd ? 0x21 : compressed ? 0x24 : 0x23]); // '!', '$', '#'
        _enc.init();
        _crc.reset();
        if (cmd) index = (index + 1) & 0xffff;

        final chars = <int>[];
        void sendByte(int a, {bool cc = true}) {
          _enc.push(a, chars);
          if (cc) _crc.update(a);
        }

        void sendWord(int a, {bool cc = true}) {
          sendByte(a & 0xff, cc: cc);
          sendByte((a >> 8) & 0xff, cc: cc);
        }

        sendWord(index);
        sendWord(payload.length);
        for (final b in payload) {
          sendByte(b);
        }
        sendWord(_crc.value, cc: false);
        _enc.flush(chars);
        io.write(chars.map((c) => c + 0x40).toList());

        if (!cmd) return;

        final ack = Uint8List(1);
        recvPacket(ack);
        if (ack[0] == 0) {
          throw XcommException(XcommError.eProtocol, 'null ACK');
        }
        return;
      } on XcommException catch (e) {
        lastError = e;
      }
    }
    throw lastError is XcommException
        ? lastError
        : XcommException(XcommError.eConnect);
  }

  /// Receives a packet into [buffer], returning the number of payload bytes
  /// written. When [burst] is true the port is switched to 2x baud for the
  /// packet body and restored afterwards (xcom.cpp RecvPacket).
  int recvPacket(Uint8List buffer, {bool burst = false}) {
    var count = 3;
    if (burst) io.setBaud(baud * 2);
    try {
      int c;
      do {
        if (_unc != -1) {
          c = _unc;
          _unc = -1;
        } else {
          c = io.read();
          if (c < 0) {
            if (--count == 0) {
              throw XcommException(XcommError.eConnect, 'receive timeout');
            }
            continue;
          }
        }
      } while (c != 0x25 && c != 0x23 && c != 0x24); // '%', '#', '$'


      _dec.init();
      _crc.reset();
      final i = _recvWord();
      if (i != index) {
        throw XcommException(XcommError.eProtocol,
            'packet index $i != $index');
      }
      var l = _recvWord() & 0x3fff;


      final recvbuf = Uint8List(0x4000);
      var payloadLen = 0;
      if (c != 0x24) {
        var n = 0;
        while (l > 0 && n < buffer.length) {
          buffer[n++] = _recvByte();
          l--;
        }
        payloadLen = n;
        while (l-- > 0) {
          _recvByte();
        }
      } else {
        for (var j = 0; j < l; j++) {
          recvbuf[j] = _recvByte();
        }
      }

      final packetCrc = _recvWord(cc: false);
      if (_crc.value != packetCrc) {
        throw XcommException(XcommError.eCrc,
            'crc ${_crc.value.toRadixString(16)} != ${packetCrc.toRadixString(16)}');
      }

      if (burst) io.setBaud(baud);

      if (c == 0x24) {
        payloadLen = _decompressPacket(buffer, recvbuf.sublist(0, l));
      }
      return payloadLen;
    } catch (_) {
      if (burst) io.setBaud(baud);
      rethrow;
    }
  }

  // -- wire byte stream ----------------------------------------------------

  int _recvByte({bool cc = true}) {
    int? a;
    while (a == null) {
      a = _dec.next(_recvC());
    }
    if (cc) _crc.update(a);
    return a;
  }

  int _recvWord({bool cc = true}) =>
      _recvByte(cc: cc) + _recvByte(cc: cc) * 256;

  int _recvC() {
    final c = io.read();
    if (c < 0) {
      throw XcommException(XcommError.eConnect, 'receive timeout');
    }
    if (c < 0x40 || c > 0xBF) {
      _unc = c;
      throw XcommException(XcommError.eProtocol,
          'unexpected byte ${c.toRadixString(16)}');
    }
    return c - 0x40;
  }

  // -- decompression -------------------------------------------------------

  /// Decompresses a '$' packet payload (xcom.cpp DecompressPacket).
  /// Header word: b15:14 = method (00 raw / 01 RLE), b13:0 = unpacked size.
  /// Returns bytes written into [buf].
  int _decompressPacket(Uint8List buf, Uint8List src) {
    final orgsize = (src[0] + src[1] * 256) & 0x3fff;
    final method = (src[1] >> 6) & 3;
    var exsize = orgsize > buf.length ? buf.length : orgsize;
    var sp = 2;
    var dp = 0;

    switch (method) {
      case 0: // uncompressed
        final n = exsize;
        buf.setRange(0, n, src, sp);
        return n;

      case 1: // RLE
        while (exsize > 0) {
          final a = src[sp++];
          if ((a & 0x80) != 0) {
            var run = (a & 0x7f) + 3;
            final b = src[sp++];
            run = run > exsize ? exsize : run;
            exsize -= run;
            buf.fillRange(dp, dp + run, b);
            dp += run;
          } else {
            var run = (a & 0x7f) + 1;
            run = run > exsize ? exsize : run;
            exsize -= run;
            buf.setRange(dp, dp + run, src, sp);
            sp += run;
            dp += run;
          }
        }
        return dp;

      default:
        throw XcommException(
            XcommError.eCompression, 'method $method');
    }
  }
}
