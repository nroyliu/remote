import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'pages/home_page.dart';
import 'services/storage_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final storage = StorageService();
  await storage.load();
  runApp(RemoteDeskApp(storage: storage));
}

class RemoteDeskApp extends StatelessWidget {
  final StorageService storage;
  const RemoteDeskApp({super.key, required this.storage});

  @override
  Widget build(BuildContext context) {
    const brandBlue = Color(0xFF002BFF);
    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    return MaterialApp(
      title: 'RemoteDesk',
      // On One UI, region/script-qualified Chinese locales can select serif glyphs.
      locale: isAndroid ? const Locale('zh') : null,
      supportedLocales: const [Locale('en', 'US'), Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: isAndroid ? 'sans-serif' : null,
        colorScheme: ColorScheme.fromSeed(
          seedColor: brandBlue,
          primary: brandBlue,
          surface: Colors.white,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF4F6FC),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: brandBlue,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: brandBlue,
            side: const BorderSide(color: Color(0x3D002BFF)),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          ),
        ),
      ),
      home: HomePage(storage: storage),
    );
  }
}
