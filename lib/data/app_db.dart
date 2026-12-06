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
  IntColumn get updateAt => integer().withDefault(const Constant(0))();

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

class ArticleReads extends Table {
  TextColumn get feedUrl => text()();
  TextColumn get guid => text()();
  BoolColumn get isRead => boolean()();
  IntColumn get updateAt => integer()();

  @override
  Set<Column> get primaryKey => {feedUrl, guid};
}

class FeedTombstones extends Table {
  TextColumn get url => text()();
  IntColumn get deletedAt => integer()();

  @override
  Set<Column> get primaryKey => {url};
}

class ArticleWithFeed {
  final Article article;
  final Feed feed;
  ArticleWithFeed(this.article, this.feed);
}

const int articlePageLength = 200;
const int retentionDays = 90;
const int feedTombstoneDays = 30;
const int dayMs = 24 * 3600 * 1000;

@DriftDatabase(tables: [Feeds, Articles, Settings, ArticleReads, FeedTombstones])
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
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            await m.addColumn(feeds, feeds.updateAt);
            await m.createTable(articleReads);
            await m.createTable(feedTombstones);
            await customStatement(
                'UPDATE feeds SET update_at = create_at WHERE update_at = 0');
            await customStatement(
                'INSERT INTO article_reads (feed_url, guid, is_read, update_at) '
                'SELECT f.url, a.guid, a.is_read, a.fetched_at '
                'FROM articles a JOIN feeds f ON f.id = a.feed_id '
                'WHERE a.is_read = 1');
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

  Future<void> deleteFeed(String id, {int? nowMs}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final feed = await feedById(id);
    await (delete(articles)..where((t) => t.feedId.equals(id))).go();
    await (delete(feeds)..where((t) => t.id.equals(id))).go();
    if (feed != null) {
      await into(feedTombstones).insertOnConflictUpdate(
        FeedTombstonesCompanion.insert(url: feed.url, deletedAt: now),
      );
      await (delete(articleReads)
            ..where((t) => t.feedUrl.equals(feed.url)))
          .go();
    }
  }

  Future<void> renameGroup(String from, String to, {int? nowMs}) =>
      (update(feeds)..where((t) => t.groupName.equals(from))).write(
        FeedsCompanion(
          groupName: Value(to),
          updateAt:
              Value(nowMs ?? DateTime.now().millisecondsSinceEpoch),
        ),
      );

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

  Future<void> setRead(String id, bool value, {int? nowMs}) async {
    final n = await (update(articles)..where((t) => t.id.equals(id)))
        .write(ArticlesCompanion(isRead: Value(value)));
    if (n == 0) return;
    await _stampReads(
      [(feedUrl: '', guid: id, isRead: value)],
      nowMs ?? DateTime.now().millisecondsSinceEpoch,
      byId: true,
    );
  }

  Future<void> _stampReads(
    List<({String feedUrl, String guid, bool isRead})> entries,
    int now, {
    bool byId = false,
  }) async {
    if (entries.isEmpty) return;
    if (byId) {
      await transaction(() async {
        for (final e in entries) {
          await customStatement(
            'INSERT INTO article_reads (feed_url, guid, is_read, update_at) '
            'SELECT f.url, a.guid, ?, ? FROM articles a '
            'JOIN feeds f ON f.id = a.feed_id WHERE a.id = ? '
            'ON CONFLICT(feed_url, guid) DO UPDATE SET '
            'is_read = excluded.is_read, update_at = excluded.update_at',
            [e.isRead ? 1 : 0, now, e.guid],
          );
        }
      });
      return;
    }
    await batch((b) {
      for (final e in entries) {
        b.insert(
          articleReads,
          ArticleReadsCompanion.insert(
            feedUrl: e.feedUrl,
            guid: e.guid,
            isRead: e.isRead,
            updateAt: now,
          ),
          mode: InsertMode.insertOrReplace,
        );
      }
    });
  }

  Future<int> markAllRead({
    String? feedId,
    String? groupName,
    String? queryLower,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final scopeIds = await _scopeArticleIds(
      feedId: feedId,
      groupName: groupName,
      queryLower: queryLower,
    );
    final q = update(articles)..where((t) => t.isRead.equals(false));
    if (scopeIds != null) {
      if (scopeIds.isEmpty) return 0;
      q.where((t) => t.id.isIn(scopeIds));
    }
    final changed =
        await q.writeReturning(const ArticlesCompanion(isRead: Value(true)));
    await _stampReads(
      [for (final r in changed) (feedUrl: '', guid: r.id, isRead: true)],
      now,
      byId: true,
    );
    return changed.length;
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

  Future<List<Feed>> allFeeds() => select(feeds).get();

  Future<List<ArticleRead>> allReadRecords() => select(articleReads).get();

  Future<List<FeedTombstone>> allFeedTombstones() =>
      select(feedTombstones).get();

  Future<List<ArticleRead>> readRecordsForFeed(String feedUrl) =>
      (select(articleReads)..where((t) => t.feedUrl.equals(feedUrl))).get();

  Future<void> upsertReadRecord({
    required String feedUrl,
    required String guid,
    required bool isRead,
    required int updateAt,
  }) =>
      into(articleReads).insertOnConflictUpdate(
        ArticleReadsCompanion.insert(
          feedUrl: feedUrl,
          guid: guid,
          isRead: isRead,
          updateAt: updateAt,
        ),
      );

  Future<int> applyArticleRead({
    required String feedUrl,
    required String guid,
    required bool isRead,
  }) {
    return customUpdate(
      'UPDATE articles SET is_read = ? WHERE guid = ? '
      'AND feed_id IN (SELECT id FROM feeds WHERE url = ?)',
      variables: [
        Variable<bool>(isRead),
        Variable<String>(guid),
        Variable<String>(feedUrl),
      ],
      updates: {articles},
      updateKind: UpdateKind.update,
    );
  }

  Future<void> deleteReadRecord(String feedUrl, String guid) =>
      (delete(articleReads)
            ..where((t) => t.feedUrl.equals(feedUrl) & t.guid.equals(guid)))
          .go();

  Future<int> deleteReadRecordsForFeed(String feedUrl) =>
      (delete(articleReads)..where((t) => t.feedUrl.equals(feedUrl))).go();

  Future<void> upsertFeedTombstone(String url, int deletedAt) =>
      into(feedTombstones).insertOnConflictUpdate(
        FeedTombstonesCompanion.insert(url: url, deletedAt: deletedAt),
      );

  Future<void> deleteFeedTombstone(String url) =>
      (delete(feedTombstones)..where((t) => t.url.equals(url))).go();

  Future<List<Article>> articlesOfFeed(String feedId) =>
      (select(articles)..where((t) => t.feedId.equals(feedId))).get();

  Future<({int reads, int tombs})> purgeSyncHistory(int nowMs) async {
    final reads = await (delete(articleReads)
          ..where((t) =>
              t.updateAt.isSmallerThanValue(nowMs - retentionDays * dayMs)))
        .go();
    final tombs = await (delete(feedTombstones)
          ..where((t) => t.deletedAt
              .isSmallerThanValue(nowMs - feedTombstoneDays * dayMs)))
        .go();
    return (reads: reads, tombs: tombs);
  }
}