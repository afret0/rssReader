import 'dart:async';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';

import 'data/app_db.dart';
import 'data/bili_manifest.dart';
import 'state/app_store.dart';
import 'state/bg_state.dart';
import 'state/playback_activity.dart';
import 'synthetic_paste.dart';
import 'ui/home_shell.dart';
import 'ui/theme.dart';
import 'ui/video_viewer.dart';
import 'ui/video_window_app.dart';
import 'update/update_checker.dart';
import 'update/update_flow.dart';
import 'update/update_installer.dart';
import 'update/update_prefs.dart';
import 'video_kernel.dart';
import 'window_setup.dart';

class DbUpdatePrefs implements UpdatePrefs {
  final AppDb db;
  DbUpdatePrefs(this.db);

  @override
  Future<String?> read(String key) => db.readSetting(key);

  @override
  Future<void> write(String key, String value) => db.writeSetting(key, value);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  installVideoKernel();
  if (isDesktopWindow) {
    final windowArgs = await _subWindowArguments();
    if (windowArgs.isNotEmpty) {
      runApp(VideoWindowApp(arguments: windowArgs));
      return;
    }
  }
  SyntheticPaste.install();
  setDefaultPlaybackActivityProbe(() => VideoSession.anyPlaying);
  final db = AppDb.open();
  final store = AppStore(db);
  await store.init();
  final bg = BgState(read: db.readSetting, write: db.writeSetting);
  await bg.init();
  await setupWindow(read: db.readSetting, write: db.writeSetting);
  await cleanupOldUpdatePackages();
  await cleanupStaleBiliManifests();
  runApp(RssApp(store: store, prefs: DbUpdatePrefs(db), bg: bg));
  unawaited(clearSelfQuarantine());
}

Future<String> _subWindowArguments() async {
  try {
    final controller = await WindowController.fromCurrentEngine();
    return controller.arguments;
  } catch (_) {
    return '';
  }
}

class RssApp extends StatefulWidget {
  final AppStore store;
  final UpdatePrefs prefs;
  final BgState? bg;
  final bool checkUpdates;
  final Future<UpdateRelease?> Function()? updateFetcher;
  final Duration updateCheckInterval;
  const RssApp({
    super.key,
    required this.store,
    required this.prefs,
    this.bg,
    this.checkUpdates = true,
    this.updateFetcher,
    this.updateCheckInterval = const Duration(minutes: 30),
  });

  @override
  State<RssApp> createState() => _RssAppState();
}

class _RssAppState extends State<RssApp> {
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();
  Timer? _updateTimer;
  ThemeData? _lightTheme;
  ThemeData? _darkTheme;
  String? _themeSans;
  double? _themeFontScale;
  double? _themeArticleFontSize;

  (ThemeData, ThemeData) _themes(AppStore store) {
    if (_lightTheme == null ||
        _themeSans != store.sans ||
        _themeFontScale != store.fontScale ||
        _themeArticleFontSize != store.articleFontSize) {
      _themeSans = store.sans;
      _themeFontScale = store.fontScale;
      _themeArticleFontSize = store.articleFontSize;
      _lightTheme = buildRssTheme(
        Brightness.light,
        sans: store.sans,
        fontScale: store.fontScale,
        articleFontSize: store.articleFontSize,
      );
      _darkTheme = buildRssTheme(
        Brightness.dark,
        sans: store.sans,
        fontScale: store.fontScale,
        articleFontSize: store.articleFontSize,
      );
    }
    return (_lightTheme!, _darkTheme!);
  }

  void _checkUpdate() {
    final context = _navigatorKey.currentContext;
    if (context != null) {
      checkUpdateSilently(widget.prefs, context, fetcher: widget.updateFetcher);
    }
  }

  @override
  void initState() {
    super.initState();
    if (!widget.checkUpdates) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkUpdate());
    _updateTimer = Timer.periodic(widget.updateCheckInterval, (_) => _checkUpdate());
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final store = widget.store;
        final (light, dark) = _themes(store);
        return MaterialApp(
          title: 'rssReader',
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          scaffoldMessengerKey: _messengerKey,
          theme: light,
          darkTheme: dark,
          themeMode: store.dark ? ThemeMode.dark : ThemeMode.light,
          home: HomeShell(store: store, prefs: widget.prefs, bg: widget.bg),
        );
      },
    );
  }
}
