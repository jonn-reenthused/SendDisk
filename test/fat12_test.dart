import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:senddisk/src/fs/fat12.dart';
import 'package:senddisk/src/protocol/d88.dart';

D88Image makeFat12Disk() {
  // 40 cyl x 2 heads x 16 x 256B, FAT12: spc=1 res=1 nfats=2 root=64ents
  // media=0xF8 spf=8 -> root at lba 17 (8 sectors), data at lba 25
  const bps = 256, spc = 1, res = 1, nfats = 2, rootEnts = 64;
  const media = 0xf8, spf = 8, spt = 16, heads = 2, totSec = 1280;
  final img = D88Image();
  img.disktype = D88.type2D;
  for (var t = 0; t < 80; t++) {
    for (var r = 1; r <= 16; r++) {
      img.tracks[t].sectors.add(D88Sector()
        ..c = t >> 1
        ..h = t & 1
        ..r = r
        ..n = 1
        ..sectors = 16
        ..length = bps
        ..data = Uint8List(bps));
    }
  }
  void wrLba(int lba, Uint8List data) {
    final t = lba ~/ 16;
    final r = lba % 16;
    img.tracks[t].sectors[r].data.setAll(0, data);
  }

  // boot sector with BPB
  final boot = Uint8List(bps);
  boot[0] = 0xeb;
  boot[1] = 0x3c;
  boot[2] = 0x90;
  final bb = ByteData.view(boot.buffer);
  bb.setUint16(11, bps, Endian.little);
  boot[13] = spc;
  bb.setUint16(14, res, Endian.little);
  boot[16] = nfats;
  bb.setUint16(17, rootEnts, Endian.little);
  bb.setUint16(19, totSec, Endian.little);
  boot[21] = media;
  bb.setUint16(22, spf, Endian.little);
  bb.setUint16(24, spt, Endian.little);
  bb.setUint16(26, heads, Endian.little);
  wrLba(0, boot);

  // FAT copies (spf sectors each) at lba 1 and 9
  final fat = Uint8List(spf * bps);
  fat[0] = media;
  fat[1] = 0xff;
  fat[2] = 0xff;
  for (var f = 0; f < nfats; f++) {
    for (var i = 0; i < spf; i++) {
      wrLba(1 + f * spf + i, fat.sublist(i * bps, (i + 1) * bps));
    }
  }
  // root dir: lba 17-18 already zero-filled -> entries end at first 0x00
  return img;
}

void main() {
  group('Fat12FileSystem', () {
    test('detects and lists a FAT12 disk', () {
      final img = makeFat12Disk();
      final fs = Fat12FileSystem.open(img);
      expect(fs, isNotNull);
      expect(fs!.fsName, contains('FAT12'));
      expect(fs.listFiles(), isEmpty);
      expect(fs.freeBytes, greaterThan(0));
    });

    test('rejects non-FAT12 images', () {
      // N88 disk: boot sector is Z80 code, BPB garbage or media<0xF0
      final n88 = D88Image()
        ..disktype = D88.type2D;
      expect(Fat12FileSystem.open(n88), isNull);
    });

    test('add, list, read, delete a file', () {
      final fs = Fat12FileSystem.open(makeFat12Disk())!;
      final data = Uint8List.fromList('HELLO DOS'.codeUnits);
      fs.addFile('HELLO.TXT', data, 0);
      final files = fs.listFiles();
      expect(files.length, 1);
      expect(files[0].displayName, 'HELLO.TXT');
      expect(files[0].typeName, 'FILE');
      expect(fs.fileSize(files[0]), data.length);
      expect(fs.readFile(files[0]), data);

      fs.deleteFile(files[0]);
      expect(fs.listFiles(), isEmpty);
    });

    test('multi-cluster file and free space accounting', () {
      final fs = Fat12FileSystem.open(makeFat12Disk())!;
      final before = fs.freeBytes;
      final big = Uint8List(700); // 3 clusters (3 sectors x 256)
      for (var i = 0; i < big.length; i++) {
        big[i] = i & 0xff;
      }
      fs.addFile('BIG.BIN', big, 0);
      expect(fs.freeBytes, before - 3 * 256);
      final e = fs.listFiles().single;
      expect(fs.readFile(e), big);
    });

    test('duplicate name rejected, name validation', () {
      final fs = Fat12FileSystem.open(makeFat12Disk())!;
      fs.addFile('A.B', Uint8List(1), 0);
      expect(() => fs.addFile('A.B', Uint8List(1), 0), throwsStateError);
      expect(() => fs.addFile('TOOLONGGG.X', Uint8List(1), 0),
          throwsArgumentError);
      expect(Fat12FileSystem.suggestName('some_file.txt'), 'SOME_FIL.TXT');
    });

    test('subdirectory navigation', () {
      final fs = Fat12FileSystem.open(makeFat12Disk())!;
      // hand-craft a subdirectory entry: name 'SUBDIR', attr 0x10,
      // cluster 2 containing one file entry + '.' '..' entries.
      final img = fs.image;
      // allocate cluster 2 in the FAT (lba 1, first fat)
      final fatSec = img.tracks[0].sectors[1].data;
      // cluster2: offset = 2 + 1 = 3 -> even -> bits at byte3-4
      fatSec[3] = 0xff;
      fatSec[4] = (fatSec[4] & 0xf0) | 0x0f;
      // mirror to second FAT copy (lba 9)
      img.tracks[0].sectors[9].data.setAll(0, fatSec.sublist(0, 256));

      // root dir entry at lba 17
      final dirSec = img.tracks[1].sectors[1].data;
      final e = Uint8List(32);
      e.setAll(0, Fat12FileSystem.fileKey83('SUBDIR'));
      e[11] = 0x10;
      ByteData.view(e.buffer).setUint16(26, 2, Endian.little);
      dirSec.setAll(0, e);

      // cluster 2 data at lba = 25 + (2-2)*1 = 25 -> track1 sec10
      final sub = img.tracks[1].sectors[9].data;
      final fe = Uint8List(32);
      fe.setAll(0, Fat12FileSystem.fileKey83('INNER.TXT'));
      fe[11] = 0x20;
      ByteData.view(fe.buffer)
        ..setUint16(26, 3, Endian.little)
        ..setUint32(28, 3, Endian.little);
      sub.setAll(0, fe);

      final files = fs.listFiles();
      expect(files.length, 1);
      expect(files[0].displayName, 'SUBDIR');
      expect(files[0].isDirectory, isTrue);

      final subFs = fs.enterDirectory(files[0])!;
      expect(subFs.parentDirectory(), isNotNull);
      final inner = subFs.listFiles();
      expect(inner.length, 1);
      expect(inner[0].displayName, 'INNER.TXT');
    });

    test('modified image serializes and re-parses', () {
      final fs = Fat12FileSystem.open(makeFat12Disk())!;
      fs.addFile('KEEP.ME',
          Uint8List.fromList('persist'.codeUnits), 0);
      final bytes = fs.image.write();
      final fs2 = Fat12FileSystem.open(D88Image.parse(bytes))!;
      final files = fs2.listFiles();
      expect(files.single.displayName, 'KEEP.ME');
      expect(fs2.readFile(files.single), 'persist'.codeUnits);
    });
  });
}
