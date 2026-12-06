import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import 'app_db.dart';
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

ArticlesCompanion articleCompanionOf(MinifluxEntry e, String localFeedId) =>
    ArticlesCompanion.insert(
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
      isRead: Value(e.isRead),
    );

class MinifluxPuller {
  final AppDb db;
  static const cursorKey = 'miniflux.cursorMs';
  static const boundSkewMs = 60 * 1000;
  static const maxEntryPages = 500;
  static const maxScopePages = 100;
  static const statusBatchLimit = 100;

  MinifluxPuller(this.db);

  Future<PullSummary> pull(MinifluxClient client, {int? feedId}) async {
    await flushReadOps(client);
    final before = await db.allFeeds();
    final serverFeeds = await client.listFeeds();
    final liveServerIds = serverFeeds.map((f) => f.id).toSet();
    for (final f in before) {
      if (!liveServerIds.contains(f.serverId)) {
        await db.deleteFeed(f.id);
        debugPrint('done, 镜像删除服务器已移除的源, serverId: ${f.serverId}');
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
    while (true) {
      final page = await client.entriesPage(
        offset: offset,
        changedAfterMs: cursor > 0 ? cursor : null,
        feedId: feedId,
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
        final existed = await db.articleById(id) != null;
        await db.upsertArticle(articleCompanionOf(e, localFeedId));
        if (existed) {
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

    if (feedId == null) {
      final watermark =
          maxChanged > boundSkewMs ? maxChanged - boundSkewMs : maxChanged;
      await db.writeSetting(cursorKey, '$watermark');
    }
    final cleaned =
        await db.cleanupExpired(DateTime.now().millisecondsSinceEpoch);
    final failed = serverFeeds.where((f) => f.parsingErrorCount > 0).length;
    debugPrint(
        'done, 拉取完成, new: $fresh, updated: $updated, serverFeeds: ${serverFeeds.length}, failedFeeds: $failed, cleaned: $cleaned, cursor: $cursor');
    return PullSummary(
      newArticles: fresh,
      updatedArticles: updated,
      serverFeeds: serverFeeds.length,
      failedFeeds: failed,
      cleanedArticles: cleaned,
    );
  }

  Future<void> flushReadOps(MinifluxClient client) async {
    final ops = await db.pendingReadOps();
    if (ops.isEmpty) return;
    var flushed = 0;
    while (flushed < ops.length) {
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
      await db.setReadOps(ops.sublist(flushed));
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