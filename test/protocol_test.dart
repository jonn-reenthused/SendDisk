import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:senddisk/src/protocol/byte_io.dart';
import 'package:senddisk/src/protocol/crc16.dart';
import 'package:senddisk/src/protocol/d88.dart';
import 'package:senddisk/src/protocol/lz77.dart';
import 'package:senddisk/src/protocol/seven_bit.dart';
import 'package:senddisk/src/protocol/writeseq.dart';
import 'package:senddisk/src/protocol/xcomm.dart';

void main() {
  group('Crc16', () {
    test('CCITT-FALSE known vector', () {
      final c = Crc16();
      for (final b in '123456789'.codeUnits) {
        c.update(b);
      }
      expect(c.value, 0x29b1);
    });

    test('init value and single byte', () {
      final c = Crc16();
      expect(c.value, 0xffff);
      c.update(0x00);
      expect(c.value, 0xe1f0);
    });
  });

  group('SevenBit codec', () {
    test('all wire chars are in 0x40-0xBF', () {
      final data = Uint8List.fromList(
          List.generate(256, (i) => i) + [0xde, 0xad, 0xbe, 0xef, 0, 255]);
      final wire = encodeSevenBit(data);
      for (final c in wire) {
        expect(c, greaterThanOrEqualTo(0x40));
        expect(c, lessThanOrEqualTo(0xbf));
      }
    });

    test('round trips arbitrary bytes', () {
      final rnd = Uint8List.fromList(List.generate(700, (i) => (i * 37) & 0xff));
      final wire = encodeSevenBit(rnd);
      // 7 data bytes per 8 wire chars, plus flush tail
      expect(wire.length, (rnd.length * 8 / 7).ceil());

      final dec = SevenBitDecoder()..init();
      final out = <int>[];
      for (final c in wire) {
        final a = dec.next(c - 0x40);
        if (a != null) out.add(a);
      }
      expect(out, rnd);
    });

    test('encoder bit-packing matches xcom.cpp semantics', () {
      // First byte 0xAA (10101010): send = d|a>>1 = 0x55 -> wire 0x55+0x40
      // remainder d = a<<6 = bit7 of a... verify stream for a known pair.
      final wire = encodeSevenBit([0xaa, 0x55]);
      // 2 bytes -> ceil(16/7) = 3 chars
      expect(wire.length, 3);
      expect(wire[0], 0x55 + 0x40);
    });
  });

  group('Lz77', () {
    Uint8List roundTrip(Uint8List src) {
      final enc = Lz77();
      final packed = Uint8List(0x4000);
      final cl = enc.encode(src, packed);
      expect(cl, greaterThan(2));
      // header: [len_lo, 0x80|len_hi]
      expect(packed[0], src.length & 0xff);
      expect(packed[1], 0x80 | (src.length >> 8));
      final out = Uint8List(src.length + 16);
      final n = Lz77.decode(out, packed, 2);
      return out.sublist(0, n);
    }

    test('repetitive data round-trips', () {
      final src = Uint8List.fromList(List.generate(
          2000, (i) => 'ABCD'.codeUnitAt(i % 4)));
      expect(roundTrip(src), src);
    });

    test('pseudorandom data round-trips', () {
      var x = 12345;
      final src = Uint8List.fromList(List.generate(3000, (i) {
        x = (x * 1103515245 + 12345) & 0x7fffffff;
        return (x >> 8) & 0xff;
      }));
      expect(roundTrip(src), src);
    });

    test('data with long runs compresses well', () {
      final src = Uint8List(4000)..fillRange(0, 4000, 0x4e);
      final enc = Lz77();
      final packed = Uint8List(0x4000);
      final cl = enc.encode(src, packed);
      expect(cl, lessThan(src.length ~/ 4));
      final out = Uint8List(4096);
      final n = Lz77.decode(out, packed, 2);
      expect(out.sublist(0, n), src);
    });

    test('mixed literals and matches round-trip', () {
      // build a mix where some sections repeat at various distances
      final src = <int>[];
      for (var i = 0; i < 100; i++) {
        src.add(i & 0xff);
      }
      src.addAll(src.sublist(0, 50)); // near repeat
      for (var i = 0; i < 30; i++) {
        src.add(0xAA);
      }
      src.addAll(src.sublist(20, 100)); // far-ish repeat
      for (var i = 0; i < 500; i++) {
        src.add((i * 7) & 0xff);
      }
      src.addAll(src.sublist(0, 100)); // farther repeat (> 0x100)
      expect(roundTrip(Uint8List.fromList(src)), Uint8List.fromList(src));
    });
  });

  group('WriteSeq', () {
    test('empty track emits format-only sequence', () {
      final seq = WriteSeq.build(0, []);
      expect(seq, [0x41, 6, 1, 6, 0x4e, 0]);
    });

    test('2HD empty track uses LE=7', () {
      final seq = WriteSeq.build(3, []);
      expect(seq, [0x41, 7, 1, 6, 0x4e, 0]);
    });

    test('normal 8-sector 2D track', () {
      // Typical 2D: 8 x 256B (n=1) MFM sectors
      final sectors = List.generate(8, (i) {
        return WIdrSector()
          ..c = 0
          ..h = 0
          ..r = i + 1
          ..n = 1
          ..density = 0x40 // MFM on the wire
          ..data = Uint8List(256);
      });
      final seq = WriteSeq.build(0, sectors);
      // header: 1|density, le, nsec, gap3, D, then 8 x CHRN
      expect(seq[0], 0x41);
      expect(seq[1], 1);
      expect(seq[2], 8);
      expect(seq[4], 0);
      // ID entries
      for (var i = 0; i < 8; i++) {
        expect(seq.sublist(5 + i * 4, 9 + i * 4), [0, 0, i + 1, 1]);
      }
      // then 8 WRITE DATA blocks: 2|density, C,H,R,N, len.w, data
      var p = 5 + 32;
      for (var i = 0; i < 8; i++) {
        expect(seq[p], 0x42);
        expect(seq[p + 5] | (seq[p + 6] << 8), 256);
        p += 7 + 256;
      }
      expect(seq[p], 0); // terminator
      expect(seq.length, p + 1);
    });

    test('bad-status sectors appear in IDs but emit no data', () {
      final sectors = [
        WIdrSector()
          ..c = 0
          ..h = 0
          ..r = 1
          ..n = 1
          ..density = 0x40
          ..data = Uint8List(256),
        WIdrSector()
          ..c = 0
          ..h = 0
          ..r = 2
          ..n = 1
          ..density = 0x40
          ..status = 0xb0
          ..data = Uint8List(256),
      ];
      final seq = WriteSeq.build(0, sectors);
      expect(seq[2], 2); // both IDs present
      // one WRITE DATA block only
      final dataStart = 5 + 8;
      expect(seq[dataStart], 0x42);
      expect(seq[dataStart + 7 + 256], 0);
      expect(seq.length, dataStart + 7 + 256 + 1);
    });
  });

  group('D88', () {
    D88Image makeImage() {
      final img = D88Image();
      img.title = 'TEST DISK';
      img.disktype = 0; // 2D
      for (var t = 0; t < 4; t++) {
        for (var r = 1; r <= 8; r++) {
          img.tracks[t].sectors.add(D88Sector()
            ..c = t >> 1
            ..h = t & 1
            ..r = r
            ..n = 1
            ..sectors = 8
            ..density = 0 // MFM in D88
            ..length = 256
            ..data = (Uint8List(256)..fillRange(0, 256, r)));
        }
      }
      return img;
    }

    test('write -> parse round-trip', () {
      final img = makeImage();
      final bytes = img.write();

      expect(bytes.length, greaterThan(D88.headerSize));
      final parsed = D88Image.parse(bytes);
      expect(parsed.title, 'TEST DISK');
      expect(parsed.disktype, 0);
      for (var t = 0; t < 4; t++) {
        expect(parsed.tracks[t].sectors.length, 8);
        expect(parsed.tracks[t].sectors[3].r, 4);
        expect(parsed.tracks[t].sectors[3].data[0], 4);
      }
      expect(parsed.tracks[10].isUnformatted, isTrue);
    });

    test('listImages enumerates a multi-image container', () {
      final a = makeImage();
      a.title = 'FIRST';
      final b = makeImage();
      b.title = 'SECOND';
      final concat = Uint8List.fromList(a.write() + b.write());
      final infos = D88Image.listImages(concat);
      expect(infos.length, 2);
      expect(infos[0].title, 'FIRST');
      expect(infos[1].title, 'SECOND');
      expect(D88Image.imageOffset(concat, 2), infos[1].offset);
      expect(D88Image.imageOffset(concat, 3), -1);
    });

    test('parses a real TransDisk-produced image', () {
      final bytes = File('test/fixtures/systemlite.d88').readAsBytesSync();
      final img = D88Image.parse(bytes);
      expect(img.disktype, 0);
      for (var t = 0; t < 80; t++) {
        expect(img.tracks[t].sectors.length, 16, reason: 'track $t');
        expect(img.tracks[t].sectors[0].r, 1);
        expect(img.tracks[t].sectors[0].n, 1);
        expect(img.tracks[t].sectors[0].length, 256);
      }
    });
  });

  group('XComm packets', () {
    /// Encodes a host-side packet exactly like sendPacket does, for tests.
    List<int> encodeHostPacket(
        int index, List<int> data, Crc16 crc) {
      final enc = SevenBitEncoder()..init();
      final chars = <int>[];
      crc.reset();
      void push(int a, {bool cc = true}) {
        enc.push(a, chars);
        if (cc) crc.update(a);
      }

      push(index & 0xff);
      push(index >> 8);
      push(data.length & 0xff);
      push(data.length >> 8);
      for (final b in data) {
        push(b);
      }
      push(crc.value & 0xff, cc: false);
      push(crc.value >> 8, cc: false);
      enc.flush(chars);
      return chars.map((c) => c + 0x40).toList();
    }

    test('command packet has correct wire structure', () {
      final io = FakeX88();
      final comm = XComm(io);
      comm.index = 0;

      // Prepare an ACK reply for the command (index 1, payload [0xFF])
      final crc = Crc16();
      io.pushReply([0x25]); // '%'
      io.pushReply(encodeHostPacket(1, [0xff], crc));

      comm.sendPacket([0x01], cmd: true);

      // wire: '!' + encoded packet
      expect(io.sent[0], 0x21);
      final dec = SevenBitDecoder()..init();
      final decoded = <int>[];
      for (var i = 1; i < io.sent.length; i++) {
        final a = dec.next(io.sent[i] - 0x40);
        if (a != null) decoded.add(a);
      }
      // index(2) + len(2) + data(1) + crc(2) = 7
      expect(decoded.length, 7);
      expect(decoded[0] | (decoded[1] << 8), 1); // index
      expect(decoded[2] | (decoded[3] << 8), 1); // length
      expect(decoded[4], 0x01); // command byte
      final c = Crc16();
      for (var i = 0; i < 5; i++) {
        c.update(decoded[i]);
      }
      expect(c.value, decoded[5] | (decoded[6] << 8));
    });

    test('recvPacket accepts and decompresses a compressed packet (RLE)', () {
      final io = FakeX88();
      final comm = XComm(io)..index = 5;

      // Build compressed packet: header word = 0x4000 | orgsize
      // RLE: 0x80|n => run of next byte (n+3), else literal n+1 bytes
      final orgData = List<int>.filled(300, 0x55) +
          [1, 2, 3, 4] +
          List<int>.filled(100, 0xAA);
      final rle = <int>[
        // run of 300: chunks of 130 max (0x7f+3)
        0x80 | 127, 0x55, // 130
        0x80 | 127, 0x55, // 130
        0x80 | 37, 0x55, // 40
        3, 1, 2, 3, 4, // 4 literals
        0x80 | 97, 0xAA, // 100
      ];
      final compressed = Uint8List.fromList(
          [(orgData.length) & 0xff, 0x40 | (orgData.length >> 8), ...rle]);

      final crc = Crc16();
      io.pushReply([0x24]); // '$'
      io.pushReply(encodeHostPacket(5, compressed, crc));

      final out = Uint8List(1024);
      final n = comm.recvPacket(out);
      expect(n, orgData.length);
      expect(out.sublist(0, n), orgData);
    });

    test('recvPacket rejects bad CRC', () {
      final io = FakeX88();
      final comm = XComm(io)..index = 2;
      final crc = Crc16();
      final packet = encodeHostPacket(2, [1, 2, 3], crc);
      packet[packet.length - 1] ^= 0x55; // corrupt trailer
      io.pushReply([0x23, ...packet]);
      expect(() => comm.recvPacket(Uint8List(16)),
          throwsA(isA<XcommException>()));
    });

    test('sendPacket retries command on missing ACK', () {
      final io = FakeX88();
      final comm = XComm(io);
      expect(() => comm.sendPacket([0x09, 0, 1, 0], cmd: true),
          throwsA(isA<XcommException>()));
      // 3 attempts, each '!' + body
      expect(io.sent.where((b) => b == 0x21).length, 3);
    });

    test('sysinfo connect handshake', () {
      final io = FakeX88();
      final comm = XComm(io);
      final crc = Crc16();
      // ACK for cmd 0x01 (index 1), then SystemInfo packet (same index)
      io.pushReply([0x25]);
      io.pushReply(encodeHostPacket(1, [0xff], crc));
      io.pushReply([0x23]);
      io.pushReply(encodeHostPacket(1, [2, 7, 1, 0x0f, 1], crc));

      comm.connect(baudRate: 9600);
      expect(comm.connected, isTrue);
      expect(comm.sysInfo!.version, '2.07');
      expect(comm.sysInfo!.is2HD, isTrue);
      expect(comm.sysInfo!.hasVariableRate, isTrue);
    });
  });
}

/// A fake PC-88 side: captures bytes written by the host, queues bytes
/// the host will read.
class FakeX88 implements ByteIo {
  final sent = <int>[];
  final Queue<int> _reply = Queue<int>();

  @override
  int read() => _reply.isEmpty ? -1 : _reply.removeFirst();

  @override
  void write(List<int> bytes) => sent.addAll(bytes);

  @override
  void setBaud(int baud) {}

  void pushReply(List<int> bytes) => _reply.addAll(bytes);
}
