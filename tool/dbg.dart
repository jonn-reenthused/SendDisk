// ignore_for_file: avoid_print
import 'dart:io';
import 'package:senddisk/src/protocol/d88.dart';
import 'package:senddisk/src/fs/n88fs.dart';
import 'package:senddisk/src/fs/fat12.dart';

void main() {
  final root = '/Users/jblanchard/Documents/Code/Retro/NEC/NEC PC-8801';
  const pats = ['Sangokushi (SR) [Set 2] (Disk C) [bad sectors]', 'Murder Club (Disk 2)', '1942 {V1 mode}', '1942.d88', 'Vermilion (Data disk C).d88', 'Internal Trouble {V1 mode}', 'Pac-Man [Set 1].d88', 'Pac-Man.d88', 'Last Target (Disk 1)', 'Multiplan (v1.07) (Disk 1)', 'Elevator Action.d88', "L'Empereur", 'PC-8801MC'];
  for (final f in Directory(root).listSync(recursive: true).whereType<File>()) {
    if (!f.path.toLowerCase().endsWith('.d88')) continue;
    if (!pats.any((p) => f.path.contains(p))) continue;
    try {
      final img = D88Image.parse(f.readAsBytesSync());
      final fs = N88FileSystem.open(img) ?? Fat12FileSystem.open(img);
      print('${f.path.split('/').last} -> ${fs?.fsName ?? "NO"} files=${fs?.listFiles().length ?? "-"}');
    } catch (e) { print('${f.path.split('/').last} -> ERR'); }
  }
}
