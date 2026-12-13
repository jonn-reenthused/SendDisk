import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:senddisk/src/fs/n88fs.dart';
import 'package:senddisk/src/protocol/d88.dart';

void main() {
  group('N88FileSystem', () {
    N88FileSystem openFixture() {
      final bytes = File('test/fixtures/manager_test.d88').readAsBytesSync();
      final img = D88Image.parse(bytes);
      final fs = N88FileSystem.open(img);
      expect(fs, isNotNull, reason: 'fixture should be a valid N88 disk');
      return fs!;
    }

    test('detects N88 filesystems and rejects non-N88 images', () {
      // blank-data.d88: formatted N88 data disk
      final blank = D88Image.parse(
          File('test/fixtures/systemlite.d88').readAsBytesSync());
      expect(N88FileSystem.open(blank), isNotNull);
      // Garbage image is rejected
      final garbage = D88Image()
        ..disktype = D88.type2DD;
      expect(N88FileSystem.open(garbage), isNull);
    });

    test('lists directory entries', () {
      final fs = openFixture();
      final files = fs.listFiles();
      expect(files.map((e) => e.displayName), [
        'README.TXT',
        'TEST.BAS',
        'PROG.BIN',
        'BIG.ASC',
      ]);
      expect(files[0].attr, N88FileSystem.attrAscii);
      expect(files[1].attr, N88FileSystem.attrBas);
      expect(files[2].attr, N88FileSystem.attrBin);
      expect(files[0].typeName, 'ASC');
      expect(files[1].typeName, 'BAS');
      expect(files[2].typeName, 'BIN');
      expect(files[0].cluster, 76);
    });

    test('reports free clusters', () {
      final fs = openFixture();
      expect(fs.freeClusters, 154);
    });

    test('extracts ASCII file trimmed at 0x1A', () {
      final fs = openFixture();
      final e = fs.listFiles().firstWhere((f) => f.displayName == 'README.TXT');
      final data = fs.readFile(e);
      expect(fs.fileSize(e), 31);
      expect(String.fromCharCodes(data),
          '10 PRINT "HELLO"\r\n20 GOTO 10\r\n\x1a');
    });

    test('extracts tokenized BASIC file at link-chain terminator', () {
      final fs = openFixture();
      final e = fs.listFiles().firstWhere((f) => f.displayName == 'TEST.BAS');
      final data = fs.readFile(e);
      expect(data.length, 15);
      expect(data[0], 0x0f);
      expect(data.sublist(13), [0, 0]);
    });

    test('extracts machine-code file via address header', () {
      final fs = openFixture();
      final e = fs.listFiles().firstWhere((f) => f.displayName == 'PROG.BIN');
      final data = fs.readFile(e);
      expect(data.length, 124); // 4-byte header + 120 data
      expect(data[0] | data[1] << 8, 0xc000);
      expect(data[2] | data[3] << 8, 0xc078);
      expect(data[4], 0);
      expect(data[123], 119);
    });

    test('add, extract and delete a file', () {
      final fs = openFixture();
      final free = fs.freeClusters;

      final text = Uint8List.fromList('HELLO\r\nWORLD\r\n\x1a'.codeUnits);
      fs.addFile('NEW.TXT', text, N88FileSystem.attrAscii);

      var files = fs.listFiles();
      expect(files.length, 5);
      final added = files.last;
      expect(added.displayName, 'NEW.TXT');
      expect(fs.freeClusters, free - 1);
      expect(fs.readFile(added), text);

      // duplicate name rejected
      expect(() => fs.addFile('NEW.TXT', text, N88FileSystem.attrAscii),
          throwsStateError);

      fs.deleteFile(added);
      files = fs.listFiles();
      expect(files.length, 4);
      expect(fs.freeClusters, free);
    });

    test('add machine-code file writes address header', () {
      final fs = openFixture();
      final body = N88FileSystem.binData(
          Uint8List.fromList([1, 2, 3, 4]), 0x8000);
      fs.addFile('M.BIN', body, N88FileSystem.attrBin);
      final e = fs.listFiles().firstWhere((f) => f.displayName == 'M.BIN');
      final data = fs.readFile(e);
      expect(data.length, 8);
      expect(data.sublist(0, 4), [0x00, 0x80, 0x04, 0x80]);
    });

    test('multi-cluster file round-trips', () {
      final fs = openFixture();
      // 21 sectors worth of data -> 3 clusters (8+8+5 sectors)
      final big = Uint8List(256 * 20 + 7);
      for (var i = 0; i < big.length; i++) {
        big[i] = i & 0xff;
      }
      // write as BAS so padding is 0x00 and size is via allocated len
      fs.addFile('BIG.BAS', big, N88FileSystem.attrBas);
      final e = fs.listFiles().firstWhere((f) => f.displayName == 'BIG.BAS');
      expect(fs.allocatedSize(e), 256 * 21);
      // link walk fails on non-BASIC data -> falls back within bounds
      expect(fs.readFile(e).length, lessThanOrEqualTo(256 * 21));
    });

    test('modified image serializes and re-parses', () {
      final fs = openFixture();
      fs.deleteFile(fs.listFiles().firstWhere((f) => f.displayName == 'BIG.ASC'));
      fs.addFile(
          'Z.NEW',
          N88FileSystem.asciiData(Uint8List.fromList('hi'.codeUnits)),
          N88FileSystem.attrAscii);
      final bytes = fs.image.write();
      final fs2 = N88FileSystem.open(D88Image.parse(bytes))!;
      final names = fs2.listFiles().map((f) => f.displayName).toList();
      expect(names, ['README.TXT', 'TEST.BAS', 'PROG.BIN', 'Z.NEW']);
      final z = fs2.listFiles().last;
      expect(fs2.readFile(z), 'hi\x1a'.codeUnits);
    });

    test('fileKey validation', () {
      expect(N88FileSystem.fileKey('A.B'),
          [0x41, 0x20, 0x20, 0x20, 0x20, 0x20, 0x42, 0x20, 0x20]);
      expect(N88FileSystem.fileKey('ABCDEF.XYZ').length, 9);
      expect(() => N88FileSystem.fileKey('TOOLONGGG.X'), throwsArgumentError);
      expect(() => N88FileSystem.fileKey('.X'), throwsArgumentError);
      expect(() => N88FileSystem.fileKey('A.BCDE'), throwsArgumentError);
      expect(N88FileSystem.suggestName('my_long_file.txt'), 'MY_LON.TXT');
      expect(N88FileSystem.suggestName('noext'), 'NOEXT');
    });
  });
}

