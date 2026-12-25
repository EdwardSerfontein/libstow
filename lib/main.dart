import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/app_state.dart';
import 'src/rust/frb_generated.dart';
import 'src/ui/home_page.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  final state = AppState();
  // .zim files opened from Explorer while Libstow is already running arrive here.
  const MethodChannel('libstow/open').setMethodCallHandler((call) async {
    if (call.method == 'open' && call.arguments is String) {
      final files = (call.arguments as String)
          .split('\n')
          .map((f) => f.trim())
          .where((f) => f.isNotEmpty)
          .toList();
      state.openFiles(files);
    }
  });
  await state.start(files: args);
  runApp(LibstowApp(state: state));
}

class LibstowApp extends StatelessWidget {
  const LibstowApp({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2E5EAA);
    return MaterialApp(
      title: 'Libstow',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: seed),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: HomePage(state: state),
    );
  }
}
