import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import 'app_db.dart';
import 'feed_fetcher.dart';
import 'sync_client.dart';
import 'sync_model.dart';

class SyncResult {
  final int feedsAdded;
  final int feedsUpdated;
  final int feedsRemoved;
  final int readsApplied;
  final int uploadedFeeds;
  final int uploadedReads;
  final int uploadedTombs;
  final bool uploaded;

  const SyncResult({
    required this.feedsAdded,
    required this.feedsUpdated,
    required this.feedsRemoved,
    required this.readsApplied,
    required this.uploadedFeeds,
    required this.uploadedReads,
    required this.uploadedTombs,
    required this.uploaded,
  });
}

class _FeedApply {
  final String id;
  final String? fetchUrl;
  final String? rehomeFromUrl;
  const _FeedApply(this.id, {this.fetchUrl, this.rehomeFromUrl});
}

class SyncEngine {
  final AppDb db;
  final String device;
  final FeedFetcher fetcher;
  final int Function() nowMs;

  SyncEngine(
    this.db, {
    required this.device,
    FeedFetcher? fetcher,
    int Function()? nowMs,
  }) : fetcher = fetcher ?? FeedFetcher(db),
       nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  Future<SyncResult> sync(SyncClient client) async {
    final raw = await client.download();
    final remote = raw == null ? SyncSnapshot() : SyncSnapshot.decode(raw);
    final applies = await _merge(remote);
    final merged = await buildLocalSnapshot();
    final before = raw == null ? '' : _canonical(remote);
    final after = _canonical(merged);
    final uploaded = before != after;
    if (uploaded) await client.upload(_ordered(merged).encode());
    final purged = await db.purgeSyncHistory(nowMs());
    if (purged.reads > 0 || purged.tombs > 0) {
      debugPrint(
        'done, 清理过期同步记录, reads: ${purged.reads}, tombs: ${purged.tombs}',
      );
    }
    for (final a in applies) {
      try {
        if (a.rehomeFromUrl != null) {
          await _rehome(a.id, a.rehomeFromUrl!);
        }
        if (a.fetchUrl != null) {
          final feed = await db.feedById(a.id);
          if (feed != null) {
            await fetcher.refreshFeed(feed);
            for (final r in await db.readRecordsForFeed(feed.url)) {
              await _applyReadRecord(r.feedUrl, r.guid, r.isRead);
            }
          }
        }
      } catch (e) {
        debugPrint(
          'fail, 同步后置抓取失败, feedId: ${a.id}, '
          'fetchUrl: ${a.fetchUrl}, err: $e',
        );
      }
    }
    final result = SyncResult(
      feedsAdded: applies.where((a) => a.fetchUrl != null).length,
      feedsUpdated: applies.where((a) => a.fetchUrl == null).length,
      feedsRemoved: _removedCount,
      readsApplied: _readsApplied,
      uploadedFeeds: merged.feeds.length,
      uploadedReads: merged.reads.length,
      uploadedTombs: merged.tombs.length,
      uploaded: uploaded,
    );
    debugPrint(
      'done, 云同步完成, added: ${result.feedsAdded}, '
      'updated: ${result.feedsUpdated}, removed: ${result.feedsRemoved}, '
      'readsApplied: ${result.readsApplied}, uploaded: $uploaded, '
      'cloudFeeds: ${merged.feeds.length}, cloudReads: ${merged.reads.length}, '
      'cloudTombs: ${merged.tombs.length}',
    );
    return result;
  }

  int _removedCount = 0;
  int _readsApplied = 0;
  final _appliedReadKeys = <String>{};

  Future<void> _applyReadRecord(
      String feedUrl, String guid, bool isRead) async {
    final n = await db.applyArticleRead(
      feedUrl: feedUrl,
      guid: guid,
      isRead: isRead,
    );
    if (n > 0 && _appliedReadKeys.add('$feedUrl\n$guid')) _readsApplied++;
  }

  Future<List<_FeedApply>> _merge(SyncSnapshot remote) async {
    _removedCount = 0;
    _readsApplied = 0;
    _appliedReadKeys.clear();
    final now = nowMs();
    final applies = <_FeedApply>[];
    final localFeeds = await db.allFeeds();
    final byId = {for (final f in localFeeds) f.id: f};
    final byUrl = {for (final f in localFeeds) f.url: f};
    final remoteById = Map<String, SyncFeedRecord>.from(remote.feeds);

    final localTombs = await db.allFeedTombstones();
    final tombAt = {for (final t in localTombs) t.url: t.deletedAt};
    for (final rt in remote.tombs.values) {
      final lt = tombAt[rt.url];
      if (lt == null ||
          syncWins(rt.deletedAt, rt.device, lt, device)) {
        await db.upsertFeedTombstone(rt.url, rt.deletedAt);
        tombAt[rt.url] = rt.deletedAt;
      }
    }
    for (final url in tombAt.keys.toList()) {
      final live = byUrl[url];
      if (live == null) continue;
      final deletedAt = tombAt[url]!;
      if (deletedAt >= live.updateAt) {
        await db.deleteFeed(live.id, nowMs: now);
        _removedCount++;
        byId.remove(live.id);
        byUrl.remove(url);
        remoteById.remove(live.id);
        debugPrint('hit, 云端墓碑删除本地订阅, url: $url, deletedAt: $deletedAt');
      } else {
        await db.deleteFeedTombstone(url);
        tombAt.remove(url);
        debugPrint('skip, 订阅在删除后被重新编辑, 保留订阅并清墓碑, url: $url');
      }
    }

    final remoteIds = remoteById.keys.toList()
      ..sort((a, b) {
        final ra = remoteById[a]!;
        final rb = remoteById[b]!;
        if (ra.createAt != rb.createAt) {
          return ra.createAt.compareTo(rb.createAt);
        }
        return a.compareTo(b);
      });
    for (final id in remoteIds) {
      final rf = remoteById[id]!;
      final tombAtUrl = tombAt[rf.url];
      if (tombAtUrl != null && tombAtUrl >= rf.updateAt) {
        debugPrint('skip, 云端订阅已被墓碑覆盖, url: ${rf.url}');
        continue;
      }
      final local = byId[id];
      if (local == null) {
        final urlOwner = byUrl[rf.url];
        if (urlOwner != null) {
          final winner = _dedupeWinner(
            urlOwner.id,
            urlOwner.createAt,
            urlOwner.updateAt,
            rf,
          );
          if (winner == urlOwner.id) {
            debugPrint(
              'skip, 同 URL 重复订阅保留本地, url: ${rf.url}, '
              'keep: ${urlOwner.id}, drop: ${rf.id}',
            );
            continue;
          }
          final keptReads = await db.readRecordsForFeed(rf.url);
          await db.deleteFeed(urlOwner.id, nowMs: now);
          byId.remove(urlOwner.id);
          byUrl.remove(rf.url);
          await db.deleteFeedTombstone(rf.url);
          await db.insertFeed(_feedCompanion(rf));
          byId[rf.id] = (await db.feedById(rf.id))!;
          byUrl[rf.url] = byId[rf.id]!;
          for (final r in keptReads) {
            await db.upsertReadRecord(
              feedUrl: r.feedUrl,
              guid: r.guid,
              isRead: r.isRead,
              updateAt: r.updateAt,
            );
          }
          applies.add(_FeedApply(rf.id, fetchUrl: rf.url));
          debugPrint(
            'hit, 同 URL 重复订阅保留先创建方, url: ${rf.url}, '
            'keep: ${rf.id}, drop: ${urlOwner.id}',
          );
          continue;
        }
        await db.insertFeed(_feedCompanion(rf));
        byId[rf.id] = (await db.feedById(rf.id))!;
        byUrl[rf.url] = byId[rf.id]!;
        applies.add(_FeedApply(rf.id, fetchUrl: rf.url));
        debugPrint('hit, 云端新增订阅落库, url: ${rf.url}, id: ${rf.id}');
        continue;
      }
      if (local.url != rf.url) {
        final urlOwner = byUrl[rf.url];
        if (urlOwner != null && urlOwner.id != id) {
          final winner = _dedupeWinner(
            urlOwner.id,
            urlOwner.createAt,
            urlOwner.updateAt,
            rf,
          );
          if (winner == urlOwner.id) {
            final droppedUrl = local.url;
            final droppedReads = await db.readRecordsForFeed(droppedUrl);
            await db.deleteFeed(local.id, nowMs: now);
            _removedCount++;
            byId.remove(local.id);
            byUrl.remove(local.url);
            await _redirectReads(urlOwner.id, droppedUrl, droppedReads);
            debugPrint(
              'hit, 改 URL 撞已有订阅, 保留先创建方, url: ${rf.url}, '
              'keep: ${urlOwner.id}, drop: ${local.id}',
            );
            continue;
          }
          final keptReads = await db.readRecordsForFeed(rf.url);
          await db.deleteFeed(urlOwner.id, nowMs: now);
          byId.remove(urlOwner.id);
          byUrl.remove(rf.url);
          await db.deleteFeedTombstone(rf.url);
          for (final r in keptReads) {
            await db.upsertReadRecord(
              feedUrl: r.feedUrl,
              guid: r.guid,
              isRead: r.isRead,
              updateAt: r.updateAt,
            );
          }
          debugPrint(
            'hit, 改 URL 撞已有订阅, 保留后改方, url: ${rf.url}, '
            'keep: ${rf.id}, drop: ${urlOwner.id}',
          );
        }
        final oldUrl = local.url;
        await db.patchFeed(
          id,
          FeedsCompanion(
            url: Value(rf.url),
            etag: const Value(null),
            lastModified: const Value(null),
            updateAt: Value(rf.updateAt),
          ),
        );
        byUrl.remove(oldUrl);
        byId[id] = (await db.feedById(id))!;
        byUrl[rf.url] = byId[id]!;
        await db.deleteFeedTombstone(rf.url);
        applies.add(_FeedApply(id, fetchUrl: rf.url, rehomeFromUrl: oldUrl));
        debugPrint('hit, 云端更新订阅 URL, id: $id, $oldUrl -> ${rf.url}');
        continue;
      }
      if (syncWins(rf.updateAt, rf.device, local.updateAt, device)) {
        await db.patchFeed(
          id,
          FeedsCompanion(
            customTitle: Value(rf.customTitle),
            groupName: Value(rf.groupName),
            title: Value(local.title.isEmpty ? rf.title : local.title),
            updateAt: Value(rf.updateAt),
          ),
        );
        byId[id] = (await db.feedById(id))!;
        applies.add(_FeedApply(id));
        debugPrint('hit, 云端更新订阅字段, id: $id, updateAt: ${rf.updateAt}');
      }
    }

    final localReads = await db.allReadRecords();
    final readAt = {
      for (final r in localReads) '${r.feedUrl}\n${r.guid}': r.updateAt,
    };
    for (final rr in remote.reads.values) {
      if (tombAt.containsKey(rr.feedUrl)) continue;
      final key = rr.key;
      final lt = readAt[key];
      if (lt != null && !syncWins(rr.updateAt, rr.device, lt, device)) {
        continue;
      }
      await db.upsertReadRecord(
        feedUrl: rr.feedUrl,
        guid: rr.guid,
        isRead: rr.isRead,
        updateAt: rr.updateAt,
      );
      readAt[key] = rr.updateAt;
      await _applyReadRecord(rr.feedUrl, rr.guid, rr.isRead);
    }
    return applies;
  }

  String _dedupeWinner(
    String localId,
    int localCreateAt,
    int localUpdateAt,
    SyncFeedRecord remote,
  ) {
    if (localCreateAt != remote.createAt) {
      return localCreateAt < remote.createAt ? localId : remote.id;
    }
    return syncWins(remote.updateAt, remote.device, localUpdateAt, device)
        ? remote.id
        : localId;
  }

  FeedsCompanion _feedCompanion(SyncFeedRecord rf) => FeedsCompanion.insert(
    id: rf.id,
    url: rf.url,
    title: Value(rf.title),
    customTitle: Value(rf.customTitle),
    groupName: Value(rf.groupName),
    createAt: rf.createAt,
    updateAt: Value(rf.updateAt),
  );

  Future<void> _rehome(String keepId, String oldUrl) async {
    final records = await db.readRecordsForFeed(oldUrl);
    if (records.isEmpty) return;
    final keep = (await db.feedById(keepId))!;
    for (final r in records) {
      await db.upsertReadRecord(
        feedUrl: keep.url,
        guid: r.guid,
        isRead: r.isRead,
        updateAt: r.updateAt,
      );
      await db.applyArticleRead(
        feedUrl: keep.url,
        guid: r.guid,
        isRead: r.isRead,
      );
    }
    await db.deleteReadRecordsForFeed(oldUrl);
    debugPrint(
      'done, 已读记录随订阅 URL 迁移, keep: $keepId, '
      'oldUrl: $oldUrl, records: ${records.length}',
    );
  }

  Future<void> _redirectReads(
    String keepId,
    String droppedUrl,
    List<ArticleRead> records,
  ) async {
    if (records.isEmpty) return;
    final keep = (await db.feedById(keepId))!;
    final guids = <String>{
      for (final a in await db.articlesOfFeed(keepId)) a.guid,
    };
    for (final r in records) {
      if (!guids.contains(r.guid)) continue;
      await db.upsertReadRecord(
        feedUrl: keep.url,
        guid: r.guid,
        isRead: r.isRead,
        updateAt: r.updateAt,
      );
      await db.applyArticleRead(
        feedUrl: keep.url,
        guid: r.guid,
        isRead: r.isRead,
      );
    }
    await db.deleteReadRecordsForFeed(droppedUrl);
    if (records.isNotEmpty) {
      debugPrint(
        'done, 被合并订阅的已读记录转移, keep: $keepId, '
        'droppedUrl: $droppedUrl, records: ${records.length}',
      );
    }
  }

  Future<SyncSnapshot> buildLocalSnapshot() async {
    final snap = SyncSnapshot();
    for (final t in await db.allFeedTombstones()) {
      snap.tombs[t.url] = SyncTombRecord(
        url: t.url,
        deletedAt: t.deletedAt,
        device: device,
      );
    }
    for (final f in await db.allFeeds()) {
      snap.feeds[f.id] = SyncFeedRecord(
        id: f.id,
        url: f.url,
        title: f.title,
        customTitle: f.customTitle,
        groupName: f.groupName,
        createAt: f.createAt,
        updateAt: f.updateAt,
        device: device,
      );
    }
    for (final r in await db.allReadRecords()) {
      if (snap.tombs.containsKey(r.feedUrl)) continue;
      snap.reads['${r.feedUrl}\n${r.guid}'] = SyncReadRecord(
        feedUrl: r.feedUrl,
        guid: r.guid,
        isRead: r.isRead,
        updateAt: r.updateAt,
        device: device,
      );
    }
    return snap;
  }

  SyncSnapshot _ordered(SyncSnapshot s) {
    final feeds = s.feeds.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final reads = s.reads.values.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final tombs = s.tombs.values.toList()
      ..sort((a, b) => a.url.compareTo(b.url));
    return SyncSnapshot(
      feeds: {for (final f in feeds) f.id: f},
      reads: {for (final r in reads) r.key: r},
      tombs: {for (final t in tombs) t.url: t},
    );
  }

  String _canonical(SyncSnapshot s) {
    final ordered = _ordered(s);
    return SyncSnapshot(
      feeds: {
        for (final e in ordered.feeds.entries)
          e.key: e.value.copyWith(device: ''),
      },
      reads: {
        for (final e in ordered.reads.entries)
          e.key: e.value.copyWith(device: ''),
      },
      tombs: {
        for (final e in ordered.tombs.entries)
          e.key: e.value.copyWith(device: ''),
      },
    ).encode();
  }
}
