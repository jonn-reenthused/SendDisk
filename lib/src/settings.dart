import 'package:shared_preferences/shared_preferences.dart';

/// Persistent app settings, equivalent to XDISKWIN2.INI.
class AppSettings {
  String port = '';
  int baud = 9600;
  bool highSpeed = true;
  bool verbose = false;
  int mode = 0;
  String outputFolder = '';
  String fileName = '';
  String diskTitle = '';
  bool protect = false;
  int drive = 1;
  int media = -1; // -1 auto, 0=2D, 1=2DD, 3=2HD
  String lastDir = ''; // last folder used by the image manager pickers


  static Future<AppSettings> load() async {
    final p = await SharedPreferences.getInstance();
    final s = AppSettings();
    s.port = p.getString('port') ?? '';
    s.baud = p.getInt('baud') ?? 9600;
    s.highSpeed = p.getBool('highSpeed') ?? true;
    s.verbose = p.getBool('verbose') ?? false;
    s.mode = p.getInt('mode') ?? 0;
    s.outputFolder = p.getString('outputFolder') ?? '';
    s.fileName = p.getString('fileName') ?? '';
    s.diskTitle = p.getString('diskTitle') ?? '';
    s.protect = p.getBool('protect') ?? false;
    s.drive = p.getInt('drive') ?? 1;
    s.media = p.getInt('media') ?? -1;
    s.lastDir = p.getString('lastDir') ?? '';
    return s;
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('port', port);
    await p.setInt('baud', baud);
    await p.setBool('highSpeed', highSpeed);
    await p.setBool('verbose', verbose);
    await p.setInt('mode', mode);
    await p.setString('outputFolder', outputFolder);
    await p.setString('fileName', fileName);
    await p.setString('diskTitle', diskTitle);
    await p.setBool('protect', protect);
    await p.setInt('drive', drive);
    await p.setInt('media', media);
    await p.setString('lastDir', lastDir);
  }
}
