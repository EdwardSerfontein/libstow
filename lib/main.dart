import 'package:material_ui/material_ui.dart';

import 'src/app_state.dart';
import 'src/rust/frb_generated.dart';
import 'src/ui/home_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  final state = AppState();
  await state.start();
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
