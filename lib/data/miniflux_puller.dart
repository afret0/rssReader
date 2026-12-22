import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'article_filter.dart';
import 'html_plain.dart';
import 'miniflux_client.dart';

class PullSummary {
  final int newArticles;
  final int updatedArticles;
  final int serverFeeds;
  final int failedFeeds;
  final int cleanedArticles;
  PullSummary({
    required this.newArticles,
    required this.updatedArticles,
    required this.serverFeeds,
    required this.failedFeeds,
    required this.cleanedArticles,
  });
}

ArticlesCompanion articleCompanionOf(
  MinifluxEntry e,
  String localFeedId, {
  bool? isRead,
  bool starred = false,
  int starredAt = 0,
}) => ArticlesCompanion.insert(
  id: 'mf-${e.id}',
  feedId: localFeedId,
  title: e.title,
  link: Value(e.url),
  author: Value(e.author),
  contentHtml: Value(e.content),
  plain: Value(htmlToPlain(e.content)),
  plainLower: Value(makePlainLower(e.title, e.content)),
  publishedAt: e.publishedAtMs,
  fetchedAt: e.createdAtMs > 0 ? e.createdAtMs : e.publishedAtMs,
  changedAt: Value(e.changedAtMs),
  isRead: Value(isRead ?? e.isRead),
  starred: Value(starred),
  starredAt: Value(starredAt),
);

class _PendingShield {
  final Set<int> entries = {};
  final Set<int> stars = {};
  final Set<int> feeds = {};
  final Set<int> categories = {};
  bool user = false;

  _PendingShield(List<ReadOp> ops) {
    for (final op in ops) {
      switch (op.kind) {
        case 'entry':
          entries.add(op.id);
        case 'star':
          stars.add(op.id);
        case 'feed':
          feeds.add(op.id);
        case 'category':
          categories.add(op.id);
        case 'user':
          user = true;
      }
    }
  }

}

class MinifluxPuller {
  final AppDb db;
  static const cursorKey = 'miniflux.cursorMs';
  static const starBackfillKey = 'miniflux.starBackfilled';
  static const starRetentionDaysKey = 'star.retentionDays';
  static const lossProtectKey = 'sync.lossProtect';
  static const boundSkewMs = 60 * 1000;
  static const maxEntryPages = 500;
  static const maxScopePages = 100;
  static const statusBatchLimit = 100;
  static const blockedLogLimit = 20;

  MinifluxPuller(this.db);

  Future<PullSummary> pull(MinifluxClient client, {int? feedId}) async {
    await flushReadOps(client);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final before = await db.allFeeds();
    final serverFeeds = await client.listFeeds();
    final liveServerIds = serverFeeds.map((f) => f.id).toSet();
    final lossProtect = (await db.readSetting(lossProtectKey)) != 'false';
    if (lossProtect && serverFeeds.isEmpty && before.isNotEmpty) {
      debugPrint('skip, 服务器订阅列表为空但本地有镜像, 保护开启不删除本地, '
          'localFeeds: ${before.length}');
    } else {
      for (final f in before) {
        if (!liveServerIds.contains(f.serverId)) {
          await db.deleteFeed(f.id);
          debugPrint('done, 镜像删除服务器已移除的源, serverId: ${f.serverId}');
        }
      }
    }
    final localByServerId = {
      for (final f in await db.allFeeds()) f.serverId: f,
    };
    final createBase = DateTime.now().millisecondsSinceEpoch;
    final ordered = [...serverFeeds]..sort((a, b) => a.id.compareTo(b.id));
    for (var i = 0; i < ordered.length; i++) {
      final sf = ordered[i];
      final local = localByServerId[sf.id];
      await db.upsertFeed(FeedsCompanion.insert(
        id: local?.id ?? 'mf-${sf.id}',
        serverId: Value(sf.id),
        url: sf.feedUrl,
        title: Value(sf.title),
        groupName: Value(sf.categoryTitle),
        categoryId: Value(sf.categoryId),
        lastFetchAt: Value(sf.checkedAtMs),
        lastError: Value(sf.parsingError.isEmpty ? null : sf.parsingError),
        errorCount: Value(sf.parsingErrorCount),
        createAt: local?.createAt ?? (createBase + i),
      ));
    }

    final knownServerIds = liveServerIds.union(
      before.map((f) => f.serverId).toSet(),
    );
    final cursor = int.tryParse(await db.readSetting(cursorKey) ?? '') ?? 0;
    final feedRows = {for (final f in await db.allFeeds()) f.serverId: f.id};
    var fresh = 0;
    var updated = 0;
    var maxChanged = cursor;
    var offset = 0;
    var pages = 0;
    var shield = _PendingShield(await db.pendingReadOps());
    final filter = await ArticleFilter.load(db);
    var blocked = 0;
    final blockedHits = <String>[];
    while (true) {
      final page = await client.entriesPage(
        offset: offset,
        changedAfterMs: cursor > 0 ? cursor : null,
        feedId: feedId,
        direction: 'desc',
      );
      pages++;
      for (final e in page.entries) {
        if (feedId == null && e.changedAtMs > maxChanged) {
          maxChanged = e.changedAtMs;
        }
        final localFeedId = feedRows[e.feedId];
        if (localFeedId == null) {
          debugPrint(
              'skip, 文章所属源不在镜像内, feedId: ${e.feedId}, entryId: ${e.id}, known: ${knownServerIds.contains(e.feedId)}');
          continue;
        }
        final id = 'mf-${e.id}';
        final existing = await db.articleById(id);
        if (existing == null && !e.starred) {
          final keyword = filter.hit(e.title, e.feedId);
          if (keyword != null) {
            blocked++;
            if (blockedHits.length < blockedLogLimit) {
              blockedHits.add('${e.id}:$keyword');
            }
            continue;
          }
        }
        var isRead = e.isRead;
        var starred = e.starred;
        if (existing != null &&
            (existing.isRead != isRead || existing.starred != starred)) {
          shield = _PendingShield(await db.pendingReadOps());
          final keepRead = shield.user ||
              shield.entries.contains(e.id) ||
              shield.feeds.contains(e.feedId) ||
              shield.categories
                  .contains(localByServerId[e.feedId]?.categoryId);
          final keepStar = shield.stars.contains(e.id);
          if (keepRead) isRead = existing.isRead;
          if (keepStar) starred = existing.starred;
          if ((keepRead && existing.isRead != e.isRead) ||
              (keepStar && existing.starred != e.starred)) {
            debugPrint(
                'skip, 服务器快照与本地分歧且有在途操作, 保留本地状态, entryId: ${e.id}, serverRead: ${e.isRead}, localRead: ${existing.isRead}, serverStar: ${e.starred}, localStar: ${existing.starred}');
          }
        }
        final starredAt = starred
            ? (existing != null && existing.starred && existing.starredAt > 0
                ? existing.starredAt
                : nowMs)
            : 0;
        await db.upsertArticle(articleCompanionOf(
          e,
          localFeedId,
          isRead: isRead,
          starred: starred,
          starredAt: starredAt,
        ));
        if (existing != null) {
          updated++;
        } else {
          fresh++;
        }
      }
      offset += page.entries.length;
      if (page.entries.length < MinifluxClient.entryPageLimit ||
          offset >= page.total) {
        break;
      }
      if (pages >= maxEntryPages) {
        throw MinifluxException(
            'too many entry pages (> $maxEntryPages), pull aborted');
      }
    }

    if (blocked > 0) {
      debugPrint('skip, 标题黑名单拦下新文章不入库, 判定: 标题含关键字(大小写不敏感子串), '
          'blocked: $blocked, globalKeywords: ${filter.global.length}, '
          'feedRules: ${filter.byFeed.length}, hits: $blockedHits');
    }

    if (feedId == null) {
      final watermark =
          maxChanged > boundSkewMs ? maxChanged - boundSkewMs : maxChanged;
      await db.writeSetting(cursorKey, '$watermark');
      await syncStarBaseline(client, feedRows);
    }
    await expireStarred(client);
    final cleaned =
        await db.cleanupExpired(DateTime.now().millisecondsSinceEpoch);
    final failed = serverFeeds.where((f) => f.parsingErrorCount > 0).length;
    debugPrint(
        'done, 拉取完成, new: $fresh, updated: $updated, blocked: $blocked, serverFeeds: ${serverFeeds.length}, failedFeeds: $failed, cleaned: $cleaned, cursor: $cursor');
    return PullSummary(
      newArticles: fresh,
      updatedArticles: updated,
      serverFeeds: serverFeeds.length,
      failedFeeds: failed,
      cleanedArticles: cleaned,
    );
  }

  Future<void> syncStarBaseline(
    MinifluxClient client,
    Map<int, String> feedRows,
  ) async {
    if ((await db.readSetting(starBackfillKey)) == 'true') return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var offset = 0;
    var pages = 0;
    var count = 0;
    while (true) {
      final page = await client.entriesPage(
        offset: offset,
        starredOnly: true,
        order: 'id',
        direction: 'asc',
      );
      for (final e in page.entries) {
        final localFeedId = feedRows[e.feedId];
        if (localFeedId == null) {
          debugPrint('skip, 收藏回填时源不在镜像内, feedId: ${e.feedId}, entryId: ${e.id}');
          continue;
        }
        final existing = await db.articleById('mf-${e.id}');
        final starredAt =
            existing != null && existing.starred && existing.starredAt > 0
            ? existing.starredAt
            : nowMs;
        await db.upsertArticle(articleCompanionOf(
          e,
          localFeedId,
          starred: true,
          starredAt: starredAt,
        ));
        count++;
      }
      offset += page.entries.length;
      if (page.entries.length < MinifluxClient.entryPageLimit ||
          offset >= page.total) {
        break;
      }
      pages++;
      if (pages >= maxEntryPages) {
        throw MinifluxException(
            'too many starred pages (> $maxEntryPages), backfill aborted');
      }
    }
    await db.writeSetting(starBackfillKey, 'true');
    debugPrint('done, 收藏基线回填, count: $count');
  }

  Future<int> expireStarred(MinifluxClient client) async {
    final days = (int.tryParse(
              await db.readSetting(starRetentionDaysKey) ?? '',
            ) ??
            starRetentionDefaultDays)
        .clamp(starRetentionMinDays, starRetentionMaxDays);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoff = nowMs - days * 24 * 3600 * 1000;
    final expired = await db.expiredStarred(cutoff);
    if (expired.isEmpty) return 0;
    final ids = [for (final a in expired) int.parse(a.id.substring(3))];
    for (var i = 0; i < ids.length; i += statusBatchLimit) {
      final chunk = ids.skip(i).take(statusBatchLimit).toList();
      final ops = [for (final id in chunk) ReadOp.star(id, 'unstar')];
      await db.appendReadOps(ops);
      try {
        await client.setEntriesStarred(chunk, false);
        await db.removeReadOps(ops);
      } catch (e) {
        debugPrint(
            'skip, 收藏过期取消推送失败留离线队列, count: ${chunk.length}, err: $e');
      }
      for (final id in chunk) {
        await db.setStarred('mf-$id', false, 0);
      }
    }
    debugPrint('done, 收藏过期清理, days: $days, expired: ${expired.length}');
    return expired.length;
  }

  Future<void> flushReadOps(MinifluxClient client) async {
    final ops = await db.pendingReadOps();
    if (ops.isEmpty) return;
    var flushed = 0;
    while (flushed < ops.length) {
      final stepStart = flushed;
      final op = ops[flushed];
      switch (op.kind) {
        case 'entry':
          final ids = <int>[];
          var j = flushed;
          while (j < ops.length &&
              ops[j].kind == 'entry' &&
              ops[j].status == op.status &&
              ids.length < statusBatchLimit) {
            ids.add(ops[j].id);
            j++;
          }
          await client.setEntriesStatus(ids, op.status);
          flushed = j;
        case 'star':
          final ids = <int>[];
          var j = flushed;
          while (j < ops.length &&
              ops[j].kind == 'star' &&
              ops[j].status == op.status &&
              ids.length < statusBatchLimit) {
            ids.add(ops[j].id);
            j++;
          }
          await client.setEntriesStarred(ids, op.status == 'star');
          flushed = j;
        case 'feed':
          await client.markFeedRead(op.id);
          flushed++;
        case 'category':
          await client.markCategoryRead(op.id);
          flushed++;
        case 'user':
          await client.markUserRead(await client.userId());
          flushed++;
      }
      await db.removeFirstReadOps(flushed - stepStart);
    }
    debugPrint('done, 离线已读操作补推完成, count: ${ops.length}');
  }

  Future<List<int>> scopeEntryIds({
    String? feedId,
    String? groupName,
    String? queryLower,
  }) async {
    final ids = <int>[];
    int? cursor;
    var pages = 0;
    while (true) {
      final page = await db.articlesPage(
        feedId: feedId,
        groupName: groupName,
        queryLower: queryLower,
        before: cursor,
      );
      if (page.isEmpty) break;
      ids.addAll(page.map((r) => int.parse(r.article.id.substring(3))));
      if (page.length < articlePageLength) break;
      cursor = page.last.article.publishedAt;
      pages++;
      if (pages >= maxScopePages) {
        throw MinifluxException(
            'too many scope pages (> $maxScopePages), mark-read aborted');
      }
    }
    return ids;
  }
}