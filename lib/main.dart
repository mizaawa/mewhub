import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'app.dart';
import 'core/attachments.dart';
import 'core/paths.dart';
import 'data/database.dart';
import 'state/app_state.dart';
import 'state/settings_store.dart';
import 'state/tts.dart';
import 'ui/theme.dart';
import 'work/work.dart';

/// Tunes Flutter's decoded image cache on desktop platforms so HiDPI / Wayland
/// fractional-scaled surfaces do not bloat GPU texture memory or thrash on large
/// conversation threads.
void configureDesktopImageCache({ImageCache? cache, TargetPlatform? platform}) =>
    MewPerf.configureDesktopImageCache(cache: cache, platform: platform);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  configureDesktopImageCache();
  FlutterError.onError = (details) {
    debugPrint('FlutterError: ${details.exceptionAsString()}');
    if (kDebugMode) {
      FlutterError.presentError(details);
    }
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('Unhandled platform error: $error\n$stack');
    return true;
  };
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  if (!kIsWeb && Platform.isAndroid) {
    configureAndroidImagePicker();
  }
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(
      mewSystemUiOverlayStyle(WidgetsBinding.instance.platformDispatcher.platformBrightness),
    );
  }

  await AppPaths.init();
  if (!kIsWeb && Platform.isAndroid) {
    await Attachments.recoverLostChatPhotos();
  }
  final (store, db) = await (SettingsStore.load(), AppDatabase.open()).wait;
  unawaited(
    db.recordAppLaunch().catchError((Object e, StackTrace st) {
      debugPrint('recordAppLaunch failed: $e\n$st');
    }),
  );
  final app = AppState(store: store, db: db);
  await app.init();
  final workState = WorkAppState(store: store, db: db);
  try {
    await workState.init();
  } catch (e, st) {
    debugPrint('workState.init failed: $e\n$st');
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: store),
        ChangeNotifierProvider.value(value: app),
        ChangeNotifierProvider.value(value: workState),
        ChangeNotifierProvider(create: (_) => TtsService()),
      ],
      child: const MewHubApp(),
    ),
  );
}
