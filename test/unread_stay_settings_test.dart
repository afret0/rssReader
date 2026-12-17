import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/main.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/ui/settings.dart';
import 'package:rss_reader/ui/theme.dart';

void main() {
  testWidgets('已读保留滑条缺省 3 篇, 范围 0~20, 拖动落库', (tester) async {
    tester.view.physicalSize = const Size(1400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = AppDb(NativeDatabase.memory());
    final store = AppStore(db);
    await store.init();
    expect(store.unreadStayLimit, 3);
    await tester.pumpWidget(MaterialApp(
      theme: buildRssTheme(Brightness.dark),
      home: ListenableBuilder(
        listenable: store,
        builder: (_, _) => SettingsPage(store: store, prefs: DbUpdatePrefs(db)),
      ),
    ));
    await tester.pump();
    final scrollable = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(Scrollable),
        )
        .first;
    final label = find.text('已读保留');
    await tester.scrollUntilVisible(label, 200, scrollable: scrollable);
    final row = find.ancestor(of: label, matching: find.byType(Row)).first;
    final slider = tester.widget<Slider>(
      find.descendant(of: row, matching: find.byType(Slider)),
    );
    expect(slider.value, 3);
    expect(slider.min, 0);
    expect(slider.max, 20);

    slider.onChangeEnd!(7);
    await tester.pump();
    expect(store.unreadStayLimit, 7);
    expect(await db.readSetting(AppStore.unreadStayLimitKey), '7');

    store.dispose();
    await tester.pump(const Duration(milliseconds: 20));
    await db.close();
  });
}