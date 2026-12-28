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

@DataClassName('HistoryRow')
@TableIndex(name: 'history_viewed', columns: {#viewedAt})
class History extends Table {
  TextColumn get articleId => text()();
  TextColumn get feedId => text().withDefault(const Constant(''))();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get link => text().withDefault(const Constant(''))();
  TextColumn get feedTitle => text().withDefault(const Constant(''))();
  TextColumn get plainLower => text().withDefault(const Constant(''))();
  IntColumn get viewedAt => integer()();
  IntColumn get syncedAt => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {articleId};
}

class HistoryMerge {
  final String articleId;
  final String feedId;
  final String title;
  final String link;
  final String feedTitle;
  final String plainLower;
  final int viewedAt;
  final int syncedAt;
  const HistoryMerge({
    required this.articleId,
    required this.feedId,
    required this.title,
    required this.link,
    required this.feedTitle,
    required this.plainLower,
    required this.viewedAt,
    this.syncedAt = 0,
  });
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
const int retentionDays = 180;
const int starRetentionDefaultDays = 180;
const int starRetentionMinDays = 1;
const int starRetentionMaxDays = 180;

@DriftDatabase(tables: [Feeds, Articles, History, Settings])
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
  int get schemaVersion => 5;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
          await customStatement(
            'CREATE INDEX IF NOT EXISTS articles_dedup_title '
            'ON articles(trim(title))',
          );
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
          if (from < 5) {
            await m.createTable(history);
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

  Future<int> deleteArticles(List<String> ids) async {
    var removed = 0;
    for (var i = 0; i < ids.length; i += articlePageLength) {
      final chunk = ids.skip(i).take(articlePageLength).toList();
      removed += await (delete(articles)..where((t) => t.id.isIn(chunk))).go();
    }
    return removed;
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

  Stream<int> watchStarredCount({bool dedup = false}) {
    final count = articles.id.count();
    final q = selectOnly(articles)
      ..addColumns([count])
      ..where(articles.starred.equals(true));
    if (dedup) q.where(_keeperExpr);
    return q.map((row) => row.read(count)!).watchSingle();
  }

  Future<List<String>> duplicateUnreadIds() {
    return customSelect(
      'SELECT a.id FROM articles a '
      'WHERE a.is_read = 0 AND a.starred = 0 AND ${_dupLoserSql('a')}',
      readsFrom: {articles},
    ).map((r) => r.read<String>('id')).get();
  }

  Future<bool> isDupLoser(String id) async {
    final rows = await customSelect(
      'SELECT 1 FROM articles a WHERE a.id = ? AND ${_dupLoserSql('a')}',
      variables: [Variable<String>(id)],
      readsFrom: {articles},
    ).get();
    return rows.isNotEmpty;
  }

  Future<List<({String id, bool isRead, bool starred})>> sameTitleStates(
      String id) {
    return customSelect(
      'SELECT a.id, a.is_read, a.starred FROM articles a WHERE a.id <> ? '
      "AND trim(a.title) <> '' AND trim(a.title) = "
      '(SELECT trim(title) FROM articles WHERE id = ?)',
      variables: [Variable<String>(id), Variable<String>(id)],
      readsFrom: {articles},
    )
        .map((r) => (
              id: r.read<String>('id'),
              isRead: r.read<int>('is_read') != 0,
              starred: r.read<int>('starred') != 0,
            ))
        .get();
  }

  static String _dupLoserSql(String alias) =>
      "trim($alias.title) <> '' AND EXISTS (SELECT 1 FROM articles dup "
      'WHERE trim(dup.title) = trim($alias.title) AND dup.id <> $alias.id '
      'AND (dup.starred > $alias.starred OR (dup.starred = $alias.starred '
      'AND (dup.fetched_at < $alias.fetched_at '
      'OR (dup.fetched_at = $alias.fetched_at AND dup.id < $alias.id)))))';

  static Expression<bool> get _keeperExpr =>
      CustomExpression<bool>('NOT (${_dupLoserSql('articles')})');

  SimpleSelectStatement<$ArticlesTable, Article> _pageQuery({
    bool unreadOnly = false,
    bool starredOnly = false,
    String? queryLower,
    int? before,
    int? after,
    bool ascending = false,
    bool dedup = false,
  }) {
    final q = select(articles);
    if (dedup) q.where((_) => _keeperExpr);
    if (unreadOnly) q.where((t) => t.isRead.equals(false));
    if (starredOnly) q.where((t) => t.starred.equals(true));
    if (queryLower != null && queryLower.isNotEmpty) {
      q.where((t) => _instrContains(t.plainLower, queryLower));
    }
    if (before != null) {
      q.where((t) => t.publishedAt.isSmallerThanValue(before));
    }
    if (after != null) {
      q.where((t) => t.publishedAt.isBiggerThanValue(after));
    }
    q
      ..orderBy([
        (t) => ascending
            ? OrderingTerm.asc(t.publishedAt)
            : OrderingTerm.desc(t.publishedAt),
      ])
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
    int? after,
    bool ascending = false,
    bool dedup = false,
  }) async {
    if (feedId != null || groupName != null) {
      final joined = select(articles).join([
        innerJoin(feeds, feeds.id.equalsExp(articles.feedId)),
      ]);
      if (dedup) joined.where(_keeperExpr);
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
      if (after != null) {
        joined.where(articles.publishedAt.isBiggerThanValue(after));
      }
      joined
        ..orderBy([
          ascending
              ? OrderingTerm.asc(articles.publishedAt)
              : OrderingTerm.desc(articles.publishedAt),
        ])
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
      after: after,
      ascending: ascending,
      dedup: dedup,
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

  Future<List<Article>> unreadMediaPage({int? before, bool dedup = false}) {
    final q = select(articles)..where((t) => t.isRead.equals(false));
    if (dedup) q.where((_) => _keeperExpr);
    if (before != null) {
      q.where((t) => t.publishedAt.isSmallerThanValue(before));
    }
    q
      ..orderBy([(t) => OrderingTerm.desc(t.publishedAt)])
      ..limit(articlePageLength);
    return q.get();
  }

  Future<void> setRead(String id, bool value) async {
    await (update(articles)..where((t) => t.id.equals(id)))
        .write(ArticlesCompanion(isRead: Value(value)));
  }

  Future<void> setReadBulk(List<String> ids, bool value) async {
    for (var i = 0; i < ids.length; i += articlePageLength) {
      final chunk = ids.skip(i).take(articlePageLength).toList();
      await (update(articles)..where((t) => t.id.isIn(chunk)))
          .write(ArticlesCompanion(isRead: Value(value)));
    }
  }

  Future<void> setStarredBulk(
      List<String> ids, bool value, int starredAtMs) async {
    for (var i = 0; i < ids.length; i += articlePageLength) {
      final chunk = ids.skip(i).take(articlePageLength).toList();
      await (update(articles)..where((t) => t.id.isIn(chunk))).write(
        ArticlesCompanion(
          starred: Value(value),
          starredAt: Value(value ? starredAtMs : 0),
        ),
      );
    }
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

  Future<HistoryRow?> historyById(String articleId) {
    return (select(history)..where((t) => t.articleId.equals(articleId)))
        .getSingleOrNull();
  }

  static String historySnapshotKey(
    String feedId,
    String title,
    String link,
    String feedTitle,
  ) => '$feedId\n$title\n$link\n$feedTitle';

  Future<int> mergeHistory(List<HistoryMerge> rows) async {
    if (rows.isEmpty) return 0;
    var applied = 0;
    await transaction(() async {
      for (final r in rows) {
        final existing = await historyById(r.articleId);
        if (existing != null) {
          if (existing.viewedAt > r.viewedAt) continue;
          if (existing.viewedAt == r.viewedAt &&
              historySnapshotKey(
                    existing.feedId,
                    existing.title,
                    existing.link,
                    existing.feedTitle,
                  ).compareTo(
                    historySnapshotKey(
                      r.feedId,
                      r.title,
                      r.link,
                      r.feedTitle,
                    ),
                  ) >=
                  0) {
            continue;
          }
        }
        final syncedAt = existing == null
            ? r.syncedAt
            : existing.syncedAt > r.syncedAt
                ? existing.syncedAt
                : r.syncedAt;
        await into(history).insertOnConflictUpdate(
          HistoryCompanion.insert(
            articleId: r.articleId,
            feedId: Value(r.feedId),
            title: Value(r.title),
            link: Value(r.link),
            feedTitle: Value(r.feedTitle),
            plainLower: Value(r.plainLower),
            viewedAt: r.viewedAt,
            syncedAt: Value(syncedAt),
          ),
        );
        applied++;
      }
    });
    return applied;
  }

  Future<List<HistoryRow>> historyPage({String? queryLower, int? before}) {
    final q = select(history);
    if (queryLower != null && queryLower.isNotEmpty) {
      q.where((t) => _instrContains(t.plainLower, queryLower));
    }
    if (before != null) {
      q.where((t) => t.viewedAt.isSmallerThanValue(before));
    }
    q
      ..orderBy([(t) => OrderingTerm.desc(t.viewedAt)])
      ..limit(articlePageLength);
    return q.get();
  }

  Future<List<HistoryRow>> pendingHistory() {
    return (select(history)
          ..where((t) => t.viewedAt.isBiggerThan(t.syncedAt))
          ..orderBy([(t) => OrderingTerm.asc(t.viewedAt)]))
        .get();
  }

  Future<void> markHistorySynced(List<String> articleIds, int uploadedAt) async {
    if (articleIds.isEmpty) return;
    await (update(history)
          ..where((t) =>
              t.articleId.isIn(articleIds) &
              t.viewedAt.isSmallerOrEqualValue(uploadedAt)))
        .write(HistoryCompanion(syncedAt: Value(uploadedAt)));
  }

  Future<int> resetHistorySynced() {
    return update(history).write(const HistoryCompanion(syncedAt: Value(0)));
  }

  Future<int> cleanupHistory(int cutoffMs) {
    return (delete(history)
          ..where((t) => t.viewedAt.isSmallerThanValue(cutoffMs)))
        .go();
  }

  Future<List<HistoryRow>> takeExpiredHistory(int cutoffMs) {
    return transaction(() async {
      final rows = await (select(history)
            ..where((t) => t.viewedAt.isSmallerThanValue(cutoffMs)))
          .get();
      if (rows.isNotEmpty) {
        await (delete(history)
              ..where((t) => t.viewedAt.isSmallerThanValue(cutoffMs)))
            .go();
      }
      return rows;
    });
  }

  Future<int> applyHistoryTombstones(
    List<({String id, int at})> tombs,
  ) async {
    if (tombs.isEmpty) return 0;
    var removed = 0;
    await transaction(() async {
      for (final t in tombs) {
        removed += await (delete(history)
              ..where((h) =>
                  h.articleId.equals(t.id) &
                  h.viewedAt.isSmallerOrEqualValue(t.at)))
            .go();
      }
    });
    return removed;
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
  static const historyRetentionDaysKey = 'history.retentionDays';
  static const historyRetentionDefaultDays = 30;
  static const historyRetentionMaxDays = 3650;

  Future<int> historyRetentionDays() async {
    final v = int.tryParse(await readSetting(historyRetentionDaysKey) ?? '');
    if (v == null || v < 1 || v > historyRetentionMaxDays) {
      return historyRetentionDefaultDays;
    }
    return v;
  }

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

  Future<void> _readOpsLocked = Future.value();

  Future<T> _withReadOpsLock<T>(Future<T> Function() body) {
    final run = _readOpsLocked.then((_) => body());
    _readOpsLocked = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> appendReadOps(List<ReadOp> ops) {
    if (ops.isEmpty) return Future.value();
    return _withReadOpsLock(() async {
      final all = [...await pendingReadOps(), ...ops];
      await writeSetting(
        pendingReadsKey,
        jsonEncode([for (final op in all) op.toJson()]),
      );
    });
  }

  Future<void> removeFirstReadOps(int count) {
    if (count <= 0) return Future.value();
    return _withReadOpsLock(() async {
      final all = await pendingReadOps();
      await writeSetting(
        pendingReadsKey,
        jsonEncode([for (final op in all.skip(count)) op.toJson()]),
      );
    });
  }

  Future<void> removeReadOps(List<ReadOp> ops) {
    if (ops.isEmpty) return Future.value();
    return _withReadOpsLock(() async {
      final all = await pendingReadOps();
      for (final op in ops) {
        final i = all.indexWhere((e) =>
            e.kind == op.kind && e.id == op.id && e.status == op.status);
        if (i >= 0) all.removeAt(i);
      }
      await writeSetting(
        pendingReadsKey,
        jsonEncode([for (final op in all) op.toJson()]),
      );
    });
  }

  Future<void> setReadOps(List<ReadOp> ops) => _withReadOpsLock(
        () => writeSetting(
          pendingReadsKey,
          jsonEncode([for (final op in ops) op.toJson()]),
        ),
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