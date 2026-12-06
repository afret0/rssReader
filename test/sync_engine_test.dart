import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/feed_fetcher.dart';
import 'package:rss_reader/data/sync_client.dart';
import 'package:rss_reader/data/sync_engine.dart';
import 'package:rss_reader/data/sync_model.dart';

class FakeSyncClient implements SyncClient {
  String? stored;
  int uploads = 0;

  @override
  Future<String?> download() async => stored;

  @override
  Future<void> upload(String body) async {
    uploads++;
    stored = body;
  }

  @override
  Future<void> verify() async {}

  @override
  void close() {}
}

const rssBody = '''
<rss version="2.0"><channel><title>src</title>
<item><title>one</title><guid>g1</guid><description>a</description></item>
<item><title>two</title><guid>g2</guid><description>b</description></item>
</channel></rss>
''';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;
  late FakeSyncClient cloud;
  late List<String> fetchedUrls;
  late FeedFetcher fetcher;
  var now = 1000000;

  setUp(() {
    db = AppDb(NativeDatabase.memory());
    cloud = FakeSyncClient();
    fetchedUrls = [];
    now = 1000000;
    fetcher = FeedFetcher(db, client: MockClient((req) async {
      fetchedUrls.add(req.url.toString());
      return http.Response(rssBody, 200);
    }));
  });
  tearDown(() async => db.close());

  SyncEngine engine({String device = 'devB'}) => SyncEngine(
    db,
    device: device,
    fetcher: fetcher,
    nowMs: () => now,
  );

  Future<void> addFeed(
    String id,
    String url, {
    int createAt = 100,
    int updateAt = 100,
    String group = '',
  }) async {
    await db.insertFeed(FeedsCompanion.insert(
      id: id,
      url: url,
      groupName: Value(group),
      createAt: createAt,
      updateAt: Value(updateAt),
    ));
  }

  Future<void> addArticle(
    String id,
    String feedId,
    String guid, {
    bool isRead = false,
  }) async {
    await db.insertArticlesBatch([
      ArticlesCompanion.insert(
        id: id,
        feedId: feedId,
        guid: guid,
        title: 't',
        publishedAt: 1,
        fetchedAt: 1,
        isRead: Value(isRead),
      ),
    ]);
  }

  test('first sync uploads local feeds and read records', () async {
    await addFeed('f1', 'https://e.com/x');
    await addArticle('a1', 'f1', 'g1');
    await db.setRead('a1', true, nowMs: 500);
    final result = await engine(device: 'devA').sync(cloud);
    expect(result.uploaded, true);
    final snap = SyncSnapshot.decode(cloud.stored!);
    expect(snap.feeds.keys, ['f1']);
    expect(snap.reads.values.single.feedUrl, 'https://e.com/x');
    expect(snap.reads.values.single.isRead, true);
    expect(snap.reads.values.single.device, 'devA');
  });

  test('second device pulls feeds, fetches articles, applies read state',
      () async {
    await addFeed('f1', 'https://e.com/x');
    await addArticle('a1', 'f1', 'g1');
    await db.setRead('a1', true, nowMs: 500);
    await engine(device: 'devA').sync(cloud);

    final db2 = AppDb(NativeDatabase.memory());
    addTearDown(db2.close);
    final fetched2 = <String>[];
    final fetcher2 = FeedFetcher(db2, client: MockClient((req) async {
      fetched2.add(req.url.toString());
      return http.Response(rssBody, 200);
    }));
    final engine2 = SyncEngine(db2,
        device: 'devB', fetcher: fetcher2, nowMs: () => now);
    final result = await engine2.sync(cloud);
    expect(result.feedsAdded, 1);
    expect(result.readsApplied, 1);
    expect(fetched2, ['https://e.com/x']);
    final page = await db2.articlesPage();
    expect(page.length, 2);
    expect(
      page.firstWhere((e) => e.article.guid == 'g1').article.isRead,
      true,
    );
    expect(
      page.firstWhere((e) => e.article.guid == 'g2').article.isRead,
      false,
    );

    final second = await engine2.sync(cloud);
    expect(second.uploaded, true, reason: '抓取补全了订阅标题，应上传一次');
    final uploadsBefore = cloud.uploads;
    final again = await engine2.sync(cloud);
    expect(again.uploaded, false, reason: 'device 字段差异不应触发重复上传');
    expect(cloud.uploads, uploadsBefore);
  });

  test('read conflict resolves by updateAt then device', () async {
    await addFeed('f1', 'https://e.com/x');
    await addArticle('a1', 'f1', 'g1', isRead: true);
    await db.upsertReadRecord(
      feedUrl: 'https://e.com/x',
      guid: 'g1',
      isRead: true,
      updateAt: 300,
    );
    cloud.stored = SyncSnapshot(
      feeds: {
        'f1': const SyncFeedRecord(
          id: 'f1',
          url: 'https://e.com/x',
          title: '',
          customTitle: null,
          groupName: '',
          createAt: 100,
          updateAt: 100,
          device: 'devA',
        ),
      },
      reads: {
        'k': const SyncReadRecord(
          feedUrl: 'https://e.com/x',
          guid: 'g1',
          isRead: false,
          updateAt: 200,
          device: 'devA',
        ),
      },
    ).encode();
    await engine().sync(cloud);
    expect((await db.articleById('a1'))!.isRead, true,
        reason: '本地 300 晚于云端 200，保持已读');
    var snap = SyncSnapshot.decode(cloud.stored!);
    expect(snap.reads.values.single.isRead, true);

    cloud.stored = SyncSnapshot(
      reads: {
        'k': const SyncReadRecord(
          feedUrl: 'https://e.com/x',
          guid: 'g1',
          isRead: false,
          updateAt: 400,
          device: 'devA',
        ),
      },
    ).encode();
    await engine().sync(cloud);
    expect((await db.articleById('a1'))!.isRead, false,
        reason: '云端 400 晚于本地 300，翻回未读');

    await db.upsertReadRecord(
      feedUrl: 'https://e.com/x',
      guid: 'g1',
      isRead: false,
      updateAt: 500,
    );
    cloud.stored = SyncSnapshot(
      reads: {
        'k': const SyncReadRecord(
          feedUrl: 'https://e.com/x',
          guid: 'g1',
          isRead: true,
          updateAt: 500,
          device: 'devZ',
        ),
      },
    ).encode();
    await engine(device: 'devB').sync(cloud);
    expect((await db.articleById('a1'))!.isRead, true,
        reason: '同毫秒时 device 字符串大者赢，devZ > devB');
  });

  test('feed field conflict resolves by updateAt', () async {
    await addFeed('f1', 'https://e.com/x', updateAt: 300, group: 'mine');
    SyncFeedRecord remote(int updateAt, String group) => SyncFeedRecord(
      id: 'f1',
      url: 'https://e.com/x',
      title: 'rt',
      customTitle: '远程名字',
      groupName: group,
      createAt: 100,
      updateAt: updateAt,
      device: 'devA',
    );
    cloud.stored = SyncSnapshot(
      feeds: {'f1': remote(200, 'theirs')},
    ).encode();
    await engine().sync(cloud);
    expect((await db.feedById('f1'))!.groupName, 'mine');

    cloud.stored = SyncSnapshot(
      feeds: {'f1': remote(400, 'theirs')},
    ).encode();
    final result = await engine().sync(cloud);
    final feed = (await db.feedById('f1'))!;
    expect(feed.groupName, 'theirs');
    expect(feed.customTitle, '远程名字');
    expect(feed.updateAt, 400);
    expect(result.feedsUpdated, 1);
    expect(fetchedUrls, isEmpty, reason: '字段更新不应触发抓取');
  });

  test('newer tombstone deletes local feed and blocks resurrection',
      () async {
    await addFeed('f1', 'https://e.com/x', updateAt: 100);
    await addArticle('a1', 'f1', 'g1');
    cloud.stored = SyncSnapshot(
      feeds: {
        'f1': const SyncFeedRecord(
          id: 'f1',
          url: 'https://e.com/x',
          title: '',
          customTitle: null,
          groupName: '',
          createAt: 100,
          updateAt: 100,
          device: 'devA',
        ),
      },
      tombs: {
        'https://e.com/x': const SyncTombRecord(
          url: 'https://e.com/x',
          deletedAt: 200,
          device: 'devA',
        ),
      },
    ).encode();
    final result = await engine().sync(cloud);
    expect(result.feedsRemoved, 1);
    expect(await db.feedById('f1'), isNull);
    expect(await db.articlesPage(), isEmpty);
    final snap = SyncSnapshot.decode(cloud.stored!);
    expect(snap.feeds, isEmpty);
    expect(snap.tombs.keys, ['https://e.com/x']);
    expect(fetchedUrls, isEmpty);
  });

  test('tombstone older than local edit is cleared, feed kept', () async {
    await addFeed('f1', 'https://e.com/x', updateAt: 300);
    cloud.stored = SyncSnapshot(
      tombs: {
        'https://e.com/x': const SyncTombRecord(
          url: 'https://e.com/x',
          deletedAt: 200,
          device: 'devA',
        ),
      },
    ).encode();
    await engine().sync(cloud);
    expect(await db.feedById('f1'), isNotNull);
    expect(await db.allFeedTombstones(), isEmpty);
    final snap = SyncSnapshot.decode(cloud.stored!);
    expect(snap.tombs, isEmpty);
  });

  test('re-subscribe newer than tombstone re-adds the feed', () async {
    await db.upsertFeedTombstone('https://e.com/x', 200);
    cloud.stored = SyncSnapshot(
      feeds: {
        'f2': const SyncFeedRecord(
          id: 'f2',
          url: 'https://e.com/x',
          title: '',
          customTitle: null,
          groupName: '',
          createAt: 250,
          updateAt: 300,
          device: 'devA',
        ),
      },
      tombs: {
        'https://e.com/x': const SyncTombRecord(
          url: 'https://e.com/x',
          deletedAt: 200,
          device: 'devA',
        ),
      },
    ).encode();
    final result = await engine().sync(cloud);
    expect(result.feedsAdded, 1);
    expect(await db.feedById('f2'), isNotNull);
    expect(fetchedUrls, ['https://e.com/x']);
  });

  test('same-url duplicate keeps earliest created feed', () async {
    await addFeed('f1', 'https://e.com/x', createAt: 100, updateAt: 100);
    await addArticle('a1', 'f1', 'g1');
    await db.setRead('a1', true, nowMs: 150);
    cloud.stored = SyncSnapshot(
      feeds: {
        'f2': const SyncFeedRecord(
          id: 'f2',
          url: 'https://e.com/x',
          title: '',
          customTitle: null,
          groupName: 'other',
          createAt: 200,
          updateAt: 500,
          device: 'devA',
        ),
      },
    ).encode();
    final result = await engine().sync(cloud);
    expect(result.feedsAdded, 0);
    expect(await db.feedById('f1'), isNotNull);
    expect(await db.feedById('f2'), isNull);
    expect(fetchedUrls, isEmpty);
    final snap = SyncSnapshot.decode(cloud.stored!);
    expect(snap.feeds.keys, ['f1']);
    expect(snap.reads.values.single.guid, 'g1');
  });

  test('same-url duplicate favors earlier-created remote, keeps reads',
      () async {
    await addFeed('f1', 'https://e.com/x', createAt: 200, updateAt: 200);
    await addArticle('a1', 'f1', 'g1');
    await db.setRead('a1', true, nowMs: 250);
    cloud.stored = SyncSnapshot(
      feeds: {
        'f2': const SyncFeedRecord(
          id: 'f2',
          url: 'https://e.com/x',
          title: '',
          customTitle: null,
          groupName: '',
          createAt: 100,
          updateAt: 150,
          device: 'devA',
        ),
      },
    ).encode();
    final result = await engine().sync(cloud);
    expect(await db.feedById('f1'), isNull);
    expect(await db.feedById('f2'), isNotNull);
    expect(result.feedsAdded, 1);
    expect(fetchedUrls, ['https://e.com/x']);
    final records = await db.readRecordsForFeed('https://e.com/x');
    expect(records.map((r) => r.guid), contains('g1'));
    final page = await db.articlesPage(feedId: 'f2');
    expect(
      page.firstWhere((e) => e.article.guid == 'g1').article.isRead,
      true,
    );
  });

  test('feed url change rehomes read records and keeps articles', () async {
    await addFeed('f1', 'https://e.com/old', updateAt: 100);
    await addArticle('a1', 'f1', 'g1');
    await db.setRead('a1', true, nowMs: 150);
    cloud.stored = SyncSnapshot(
      feeds: {
        'f1': const SyncFeedRecord(
          id: 'f1',
          url: 'https://e.com/new',
          title: '',
          customTitle: null,
          groupName: '',
          createAt: 100,
          updateAt: 200,
          device: 'devA',
        ),
      },
    ).encode();
    await engine().sync(cloud);
    final feed = (await db.feedById('f1'))!;
    expect(feed.url, 'https://e.com/new');
    expect(feed.etag, isNull);
    expect(await db.readRecordsForFeed('https://e.com/old'), isEmpty);
    final moved = await db.readRecordsForFeed('https://e.com/new');
    expect(moved.map((r) => r.guid), contains('g1'));
    expect(await db.articleById('a1'), isNotNull);
    expect(fetchedUrls, ['https://e.com/new']);
  });

  test('corrupted cloud data fails without touching local state', () async {
    await addFeed('f1', 'https://e.com/x');
    cloud.stored = 'not json';
    expect(
      () => engine().sync(cloud),
      throwsA(isA<SyncFeedException>()),
    );
    expect(await db.feedById('f1'), isNotNull);
    expect(cloud.uploads, 0);
  });
}
