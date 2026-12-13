import 'package:material_ui/material_ui.dart';

import 'src/ui/home_page.dart';

void main() {
  runApp(const SendDiskApp());
}

class SendDiskApp extends StatelessWidget {
  const SendDiskApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SendDisk',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}
