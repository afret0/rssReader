import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path_provider/path_provider.dart';

part 'app_db.g.dart';

@TableIndex(name: 'feeds_server_id', columns: {#serverId}, unique: true)
class Feeds extends Table {
  TextColumn get id => text()();
  IntColumn get serverId => integer().withDefault(const Constant(0))();
  TextColumn get url => text().unique()();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get groupName => text().withDefault(const Constant(''))();
  IntColumn get categoryId => integer().withDefault(const Constant(0))();
  IntColumn get lastFetchAt => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  IntColumn get errorCount => integer().withDefault(const Constant(0))();
  IntColumn get createAt => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

@TableIndex(name: 'articles_published', columns: {#publishedAt})
@TableIndex(name: 'articles_fetched', columns: {#fetchedAt})
class Articles extends Table {
  TextColumn get id => text()();
  TextColumn get feedId => text().references(Feeds, #id)();
  TextColumn get title => text()();
  TextColumn get link => text().withDefault(const Constant(''))();
  TextColumn get author => text().withDefault(const Constant(''))();
  TextColumn get contentHtml => text().withDefault(const Constant(''))();
  TextColumn get plain => text().withDefault(const Constant(''))();
  TextColumn get plainLower => text().withDefault(const Constant(''))();
  IntColumn get publishedAt => integer()();
  IntColumn get fetchedAt => integer()();
  IntColumn get changedAt => integer().withDefault(const Constant(0))();
  BoolColumn get isRead => boolean().withDefault(const Constant(false))();
  BoolColumn get starred => boolean().withDefault(const Constant(false))();
  IntColumn get starredAt => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

class ArticleWithFeed {
  final Article article;
  final Feed feed;
  ArticleWithFeed(this.article, this.feed);
}

const int articlePageLength = 200;
const int retentionDays = 90;
const int starRetentionDefaultDays = 7;
const int starRetentionMinDays = 1;
const int starRetentionMaxDays = 90;

@DriftDatabase(tables: [Feeds, Articles, Settings])
class AppDb extends _$AppDb {
  AppDb(super.executor);

  AppDb.open() : super(openExecutor());

  static QueryExecutor openExecutor({String name = 'rss_reader'}) =>
      driftDatabase(
        name: name,
        native: DriftNativeOptions(
          databaseDirectory: getApplicationSupportDirectory,
        ),
        web: DriftWebOptions(
          sqlite3Wasm: Uri.parse('sqlite3.wasm'),
          driftWorker: Uri.parse('drift_worker.js'),
        ),
      );

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
        },
        onUpgrade: (m, from, to) async {
          if (from < 3) {
            await m.deleteTable('articles');
            await m.deleteTable('feeds');
            await m.createTable(feeds);
            await m.createTable(articles);
            await customStatement('DROP TABLE IF EXISTS article_reads');
            await customStatement('DROP TABLE IF EXISTS feed_tombstones');
          }
          if (from == 3) {
            await m.addColumn(articles, articles.starred);
            await m.addColumn(articles, articles.starredAt);
          }
        },
      );

  Stream<List<Feed>> watchFeeds() {
    return (select(feeds)
          ..orderBy([
            (t) => OrderingTerm.asc(t.groupName),
            (t) => OrderingTerm.asc(t.createAt),
          ]))
        .watch();
  }

  Future<Feed?> feedByUrl(String url) {
    return (select(feeds)..where((t) => t.url.equals(url))).getSingleOrNull();
  }

  Future<Feed?> feedById(String id) {
    return (select(feeds)..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<void> insertFeed(FeedsCompanion entry) =>
      into(feeds).insert(entry);

  Future<void> patchFeed(String id, FeedsCompanion patch) =>
      (update(feeds)..where((t) => t.id.equals(id))).write(patch);

  Future<void> deleteFeed(String id) async {
    await (delete(articles)..where((t) => t.feedId.equals(id))).go();
    await (delete(feeds)..where((t) => t.id.equals(id))).go();
  }

  Future<void> renameGroup(String from, String to) =>
      (update(feeds)..where((t) => t.groupName.equals(from)))
          .write(FeedsCompanion(groupName: Value(to)));

  Stream<Map<String, int>> watchUnreadByFeed() {
    final count = articles.id.count();
    final q = selectOnly(articles)
      ..addColumns([articles.feedId, count])
      ..where(articles.isRead.equals(false))
      ..groupBy([articles.feedId]);
    return q
        .map((row) =>
            MapEntry(row.read(articles.feedId)!, row.read(count)!))
        .watch()
        .map((entries) => Map.fromEntries(entries));
  }

  Stream<int> watchStarredCount() {
    final count = articles.id.count();
    final q = selectOnly(articles)
      ..addColumns([count])
      ..where(articles.starred.equals(true));
    return q.map((row) => row.read(count)!).watchSingle();
  }

  SimpleSelectStatement<$ArticlesTable, Article> _pageQuery({
    bool unreadOnly = false,
    bool starredOnly = false,
    String? queryLower,
    int? before,
  }) {
    final q = select(articles);
    if (unreadOnly) q.where((t) => t.isRead.equals(false));
    if (starredOnly) q.where((t) => t.starred.equals(true));
    if (queryLower != null && queryLower.isNotEmpty) {
      q.where((t) => _instrContains(t.plainLower, queryLower));
    }
    if (before != null) {
      q.where((t) => t.publishedAt.isSmallerThanValue(before));
    }
    q
      ..orderBy([(t) => OrderingTerm.desc(t.publishedAt)])
      ..limit(articlePageLength);
    return q;
  }

  Expression<bool> _instrContains(
      GeneratedColumn<String> column, String needle) {
    return FunctionCallExpression<int>('instr', [
      column,
      Variable<String>(needle),
    ]).isBiggerThanValue(0);
  }

  Future<List<ArticleWithFeed>> articlesPage({
    String? feedId,
    String? groupName,
    bool unreadOnly = false,
    bool starredOnly = false,
    String? queryLower,
    int? before,
  }) async {
    if (feedId != null || groupName != null) {
      final joined = select(articles).join([
        innerJoin(feeds, feeds.id.equalsExp(articles.feedId)),
      ]);
      if (feedId != null) {
        joined.where(feeds.id.equals(feedId));
      } else {
        joined.where(feeds.groupName.equals(groupName!));
      }
      if (unreadOnly) joined.where(articles.isRead.equals(false));
      if (starredOnly) joined.where(articles.starred.equals(true));
      if (queryLower != null && queryLower.isNotEmpty) {
        joined.where(_instrContains(articles.plainLower, queryLower));
      }
      if (before != null) {
        joined.where(articles.publishedAt.isSmallerThanValue(before));
      }
      joined
        ..orderBy([OrderingTerm.desc(articles.publishedAt)])
        ..limit(articlePageLength);
      final rows = await joined.get();
      return rows
          .map((r) => ArticleWithFeed(
              r.readTable(articles), r.readTable(feeds)))
          .toList();
    }
    final q = _pageQuery(
      unreadOnly: unreadOnly,
      starredOnly: starredOnly,
      queryLower: queryLower,
      before: before,
    );
    final rows = await q.get();
    if (rows.isEmpty) return [];
    final feedIds = rows.map((r) => r.feedId).toSet().toList();
    final feedRows =
        await (select(feeds)..where((t) => t.id.isIn(feedIds))).get();
    final feedMap = {for (final f in feedRows) f.id: f};
    return rows.map((r) => ArticleWithFeed(r, feedMap[r.feedId]!)).toList();
  }

  Future<Article?> articleById(String id) {
    return (select(articles)..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<void> setRead(String id, bool value) async {
    await (update(articles)..where((t) => t.id.equals(id)))
        .write(ArticlesCompanion(isRead: Value(value)));
  }

  Future<void> setStarred(String id, bool value, int starredAtMs) async {
    await (update(articles)..where((t) => t.id.equals(id))).write(
      ArticlesCompanion(
        starred: Value(value),
        starredAt: Value(value ? starredAtMs : 0),
      ),
    );
  }

  Future<List<Article>> expiredStarred(int cutoffMs) {
    return (select(articles)
          ..where((t) =>
              t.starred.equals(true) &
              t.starredAt.isBiggerThanValue(0) &
              t.starredAt.isSmallerThanValue(cutoffMs)))
        .get();
  }

  Future<List<String>> markAllRead({
    String? feedId,
    String? groupName,
    bool starredOnly = false,
    String? queryLower,
  }) async {
    final scopeIds = await _scopeArticleIds(
      feedId: feedId,
      groupName: groupName,
      starredOnly: starredOnly,
      queryLower: queryLower,
    );
    final q = update(articles)..where((t) => t.isRead.equals(false));
    if (scopeIds != null) {
      if (scopeIds.isEmpty) return [];
      q.where((t) => t.id.isIn(scopeIds));
    }
    final changed =
        await q.writeReturning(const ArticlesCompanion(isRead: Value(true)));
    return changed.map((r) => r.id).toList();
  }

  Future<List<String>?> _scopeArticleIds({
    String? feedId,
    String? groupName,
    bool starredOnly = false,
    String? queryLower,
  }) async {
    if (feedId == null &&
        groupName == null &&
        !starredOnly &&
        (queryLower == null || queryLower.isEmpty)) {
      return null;
    }
    final rows = await articlesPage(
      feedId: feedId,
      groupName: groupName,
      starredOnly: starredOnly,
      queryLower: queryLower,
    );
    final ids = <String>[];
    int? cursor;
    var page = rows;
    while (true) {
      ids.addAll(page.map((r) => r.article.id));
      if (page.length < articlePageLength) break;
      cursor = page.last.article.publishedAt;
      page = await articlesPage(
        feedId: feedId,
        groupName: groupName,
        starredOnly: starredOnly,
        queryLower: queryLower,
        before: cursor,
      );
    }
    return ids;
  }

  Future<void> insertArticlesBatch(List<ArticlesCompanion> entries) async {
    if (entries.isEmpty) return;
    await batch((b) {
      b.insertAll(articles, entries, mode: InsertMode.insertOrIgnore);
    });
  }

  Future<void> upsertArticle(ArticlesCompanion entry) =>
      into(articles).insertOnConflictUpdate(entry);

  Future<void> upsertFeed(FeedsCompanion entry) =>
      into(feeds).insertOnConflictUpdate(entry);

  Future<int> maxArticleChangedAt() async {
    final m = articles.changedAt.max();
    final q = selectOnly(articles)..addColumns([m]);
    final row = await q.getSingle();
    return row.read(m) ?? 0;
  }

  Future<int> cleanupExpired(int nowMs) {
    final cutoff = nowMs - retentionDays * 24 * 3600 * 1000;
    return (delete(articles)
          ..where((t) =>
              t.fetchedAt.isSmallerThanValue(cutoff) &
              t.starred.equals(false)))
        .go();
  }

  Future<String?> readSetting(String key) async {
    final row = await (select(settings)..where((t) => t.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }

  Future<void> writeSetting(String key, String value) =>
      into(settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: key, value: value),
      );

  Stream<String?> watchSetting(String key) {
    return (select(settings)..where((t) => t.key.equals(key)))
        .watchSingleOrNull()
        .map((row) => row?.value);
  }

  Future<List<Feed>> allFeeds() => select(feeds).get();

  static const pendingReadsKey = 'miniflux.pendingReads';

  Future<List<ReadOp>> pendingReadOps() async {
    final raw = await readSetting(pendingReadsKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final e in decoded.whereType<Map<String, dynamic>>())
          ?ReadOp.tryParse(e),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> appendReadOps(List<ReadOp> ops) async {
    if (ops.isEmpty) return;
    final all = [...await pendingReadOps(), ...ops];
    await writeSetting(
      pendingReadsKey,
      jsonEncode([for (final op in all) op.toJson()]),
    );
  }

  Future<void> setReadOps(List<ReadOp> ops) => writeSetting(
        pendingReadsKey,
        jsonEncode([for (final op in ops) op.toJson()]),
      );

  Future<void> wipeMirror() async {
    await (delete(articles)).go();
    await (delete(feeds)).go();
    await writeSetting('miniflux.cursorMs', '');
    await writeSetting('miniflux.starBackfilled', '');
    await writeSetting(pendingReadsKey, '');
  }
}

class ReadOp {
  final String kind;
  final int id;
  final String status;
  const ReadOp.entry(this.id, this.status) : kind = 'entry';
  const ReadOp.star(this.id, this.status) : kind = 'star';
  const ReadOp.feed(this.id)
    : kind = 'feed',
      status = '';
  const ReadOp.category(this.id)
    : kind = 'category',
      status = '';
  const ReadOp.user()
    : kind = 'user',
      id = 0,
      status = '';

  Map<String, dynamic> toJson() => {
    't': kind,
    if (kind != 'user') 'id': id,
    if (kind == 'entry' || kind == 'star') 's': status,
  };

  static ReadOp? tryParse(Map<String, dynamic> json) {
    final id = json['id'];
    switch (json['t']) {
      case 'entry':
        final s = json['s'];
        if (id is int && (s == 'read' || s == 'unread')) {
          return ReadOp.entry(id, s as String);
        }
      case 'star':
        final s = json['s'];
        if (id is int && (s == 'star' || s == 'unstar')) {
          return ReadOp.star(id, s as String);
        }
      case 'feed':
        if (id is int) return ReadOp.feed(id);
      case 'category':
        if (id is int) return ReadOp.category(id);
      case 'user':
        return const ReadOp.user();
    }
    return null;
  }
}