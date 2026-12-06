import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'data/app_db.dart';
import 'state/app_store.dart';
import 'state/bg_state.dart';
import 'state/sync_state.dart';
import 'synthetic_paste.dart';
import 'ui/home_shell.dart';
import 'ui/theme.dart';
import 'update/update_flow.dart';
import 'update/update_prefs.dart';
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
  SyntheticPaste.install();
  final db = AppDb.open();
  final store = AppStore(db);
  if (!kIsWeb) {
    final sync = SyncState(
      read: db.readSetting,
      write: db.writeSetting,
      db: db,
    );
    await sync.init();
    store.sync = sync;
  }
  await store.init();
  final bg = BgState(read: db.readSetting, write: db.writeSetting);
  await bg.init();
  await setupWindow(read: db.readSetting, write: db.writeSetting);
  runApp(RssApp(store: store, prefs: DbUpdatePrefs(db), bg: bg));
}

class RssApp extends StatefulWidget {
  final AppStore store;
  final UpdatePrefs prefs;
  final BgState? bg;
  final bool checkUpdates;
  const RssApp({
    super.key,
    required this.store,
    required this.prefs,
    this.bg,
    this.checkUpdates = true,
  });

  @override
  State<RssApp> createState() => _RssAppState();
}

class _RssAppState extends State<RssApp> {
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!widget.checkUpdates) return;
      final context = _navigatorKey.currentContext;
      if (context != null) {
        checkUpdateSilently(widget.prefs, context);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final store = widget.store;
        return MaterialApp(
          title: 'rssReader',
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          scaffoldMessengerKey: _messengerKey,
          theme: buildRssTheme(
            Brightness.light,
            sans: store.sans,
            fontScale: store.fontScale,
            articleFontSize: store.articleFontSize,
          ),
          darkTheme: buildRssTheme(
            Brightness.dark,
            sans: store.sans,
            fontScale: store.fontScale,
            articleFontSize: store.articleFontSize,
          ),
          themeMode: store.dark ? ThemeMode.dark : ThemeMode.light,
          home: HomeShell(store: store, prefs: widget.prefs, bg: widget.bg),
        );
      },
    );
  }
}
