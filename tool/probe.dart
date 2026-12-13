// ignore_for_file: avoid_print
import 'dart:io';
import 'package:senddisk/src/protocol/d88.dart';
import 'package:senddisk/src/fs/n88fs.dart';
import 'package:senddisk/src/fs/fat12.dart';

void main() {
  var files = 0, err = 0;
  final cnt = <String, int>{};
  final root = '/Users/jblanchard/Documents/Code/Retro/NEC/NEC PC-8801';
  for (final f in Directory(root).listSync(recursive: true).whereType<File>()) {
    if (!f.path.toLowerCase().endsWith('.d88')) continue;
    files++;
    try {
      final img = D88Image.parse(f.readAsBytesSync());
      final fs = N88FileSystem.open(img) ?? Fat12FileSystem.open(img);
      if (fs == null) {
        cnt['NOFS_dt${img.disktype.toRadixString(16)}'] = (cnt['NOFS_dt${img.disktype.toRadixString(16)}'] ?? 0) + 1;
      } else {
        cnt[fs.fsName] = (cnt[fs.fsName] ?? 0) + 1;
        fs.listFiles();
      }
    } catch (e) { err++; }
  }
  print('files=$files err=$err');
  cnt.forEach((k, v) => print('  $k: $v'));
}
