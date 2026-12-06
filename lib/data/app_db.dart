import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path_provider/path_provider.dart';

part 'app_db.g.dart';

class Feeds extends Table {
  TextColumn get id => text()();
  TextColumn get url => text().unique()();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get customTitle => text().nullable()();
  TextColumn get groupName => text().withDefault(const Constant(''))();
  TextColumn get etag => text().nullable()();
  TextColumn get lastModified => text().nullable()();
  IntColumn get lastFetchAt => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  IntColumn get createAt => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

@TableIndex(name: 'articles_feed_guid', columns: {#feedId, #guid}, unique: true)
@TableIndex(name: 'articles_published', columns: {#publishedAt})
@TableIndex(name: 'articles_fetched', columns: {#fetchedAt})
class Articles extends Table {
  TextColumn get id => text()();
  TextColumn get feedId => text().references(Feeds, #id)();
  TextColumn get guid => text()();
  TextColumn get title => text()();
  TextColumn get link => text().withDefault(const Constant(''))();
  TextColumn get author => text().withDefault(const Constant(''))();
  TextColumn get contentHtml => text().withDefault(const Constant(''))();
  TextColumn get plain => text().withDefault(const Constant(''))();
  TextColumn get plainLower => text().withDefault(const Constant(''))();
  IntColumn get publishedAt => integer()();
  IntColumn get fetchedAt => integer()();
  BoolColumn get isRead => boolean().withDefault(const Constant(false))();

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
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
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

  SimpleSelectStatement<$ArticlesTable, Article> _pageQuery({
    bool unreadOnly = false,
    String? queryLower,
    int? before,
  }) {
    final q = select(articles);
    if (unreadOnly) q.where((t) => t.isRead.equals(false));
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

  Future<void> setRead(String id, bool value) =>
      (update(articles)..where((t) => t.id.equals(id)))
          .write(ArticlesCompanion(isRead: Value(value)));

  Future<int> markAllRead({
    String? feedId,
    String? groupName,
    String? queryLower,
  }) async {
    final scopeIds = await _scopeArticleIds(
      feedId: feedId,
      groupName: groupName,
      queryLower: queryLower,
    );
    if (scopeIds == null) {
      return (update(articles)..where((t) => t.isRead.equals(false)))
          .write(const ArticlesCompanion(isRead: Value(true)));
    }
    if (scopeIds.isEmpty) return 0;
    return (update(articles)
          ..where((t) => t.id.isIn(scopeIds) & t.isRead.equals(false)))
        .write(const ArticlesCompanion(isRead: Value(true)));
  }

  Future<List<String>?> _scopeArticleIds({
    String? feedId,
    String? groupName,
    String? queryLower,
  }) async {
    if (feedId == null &&
        groupName == null &&
        (queryLower == null || queryLower.isEmpty)) {
      return null;
    }
    final rows = await articlesPage(
      feedId: feedId,
      groupName: groupName,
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
        queryLower: queryLower,
        before: cursor,
      );
    }
    return ids;
  }

  Future<Set<String>> existingGuids(String feedId) async {
    final q = selectOnly(articles)
      ..addColumns([articles.guid])
      ..where(articles.feedId.equals(feedId));
    final rows = await q.get();
    return rows.map((r) => r.read(articles.guid)!).toSet();
  }

  Future<void> insertArticlesBatch(List<ArticlesCompanion> entries) async {
    if (entries.isEmpty) return;
    await batch((b) {
      b.insertAll(articles, entries, mode: InsertMode.insertOrIgnore);
    });
  }

  Future<int> cleanupExpired(int nowMs) {
    final cutoff = nowMs - retentionDays * 24 * 3600 * 1000;
    return (delete(articles)
          ..where((t) => t.fetchedAt.isSmallerThanValue(cutoff)))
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
}