import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rss_reader/data/app_db.dart';
import 'package:rss_reader/data/author_volume_sync.dart';
import 'package:rss_reader/data/article_filter.dart';
import 'package:rss_reader/data/credential_sync.dart';
import 'package:rss_reader/data/filter_sync.dart';
import 'package:rss_reader/data/sync_client.dart';
import 'package:rss_reader/data/sync_engine.dart';
import 'package:rss_reader/data/video_progress_sync.dart';
import 'package:rss_reader/state/app_store.dart';
import 'package:rss_reader/state/history_sync_state.dart';
import 'package:rss_reader/video_gain.dart';

import 'fake_miniflux_server.dart';

class FakeBucket {
  final objects = <String, String>{};
  final log = <String>[];

  http.Client s3Client() => MockClient((req) async {
    final key = Uri.decodeComponent(req.url.path.replaceFirst('/b/', ''));
    log.add('${req.method} $key?${req.url.query}');
    if (req.method == 'GET' && req.url.queryParameters['list-type'] == '2') {
      final prefix = req.url.queryParameters['prefix'] ?? '';
      final delimiter = req.url.queryParameters['delimiter'] ?? '';
      final buffer = StringBuffer('<ListBucketResult>');
      if (delimiter == '/') {
        final dirs = <String>{};
        for (final k in objects.keys) {
          if (!k.startsWith(prefix)) continue;
          final rest = k.substring(prefix.length);
          final cut = rest.indexOf('/');
          if (cut >= 0) dirs.add('$prefix${rest.substring(0, cut + 1)}');
        }
        for (final d in dirs) {
          buffer.write('<CommonPrefixes><Prefix>$d</Prefix></CommonPrefixes>');
        }
      } else {
        for (final k in objects.keys) {
          if (k.startsWith(prefix)) {
            buffer.write('<Contents><Key>$k</Key></Contents>');
          }
        }
      }
      buffer.write('<IsTruncated>false</IsTruncated></ListBucketResult>');
      return http.Response(buffer.toString(), 200);
    }
    if (req.method == 'GET') {
      final body = objects[key];
      return body == null
          ? http.Response('<Error><Message>no</Message></Error>', 404)
          : http.Response.bytes(utf8.encode(body), 200);
    }
    if (req.method == 'PUT') {
      objects[key] = req.body;
      return http.Response('', 200);
    }
    if (req.method == 'DELETE') {
      objects.remove(key);
      return http.Response('', 204);
    }
    return http.Response('', 400);
  });

  http.Client webdavClient() => MockClient((req) async {
    final path = req.url.path;
    log.add('${req.method} $path');
    const root = '/dav/$syncRootDirName';
    String hrefOf(String key) => '/dav/$key';
    if (req.method == 'PROPFIND') {
      if (!path.startsWith('/dav')) return http.Response('', 404);
      if (path == '/dav' && req.headers['Depth'] == '0') {
        return http.Response('<D:response><D:href>/dav</D:href>'
            '<D:propstat><D:prop><D:resourcetype><D:collection/>'
            '</D:resourcetype></D:prop></D:propstat></D:response>', 207);
      }
      if (!path.startsWith(root)) return http.Response('', 404);
      final prefix = path == root
          ? '$syncRootDirName/'
          : '${path.replaceFirst('/dav/', '')}/';
      final buffer = StringBuffer('<D:multistatus xmlns:D="DAV:">');
      buffer.write('<D:response><D:href>$path</D:href>'
          '<D:propstat><D:prop><D:resourcetype><D:collection/>'
          '</D:resourcetype></D:prop></D:propstat></D:response>');
      final seen = <String>{};
      for (final k in objects.keys) {
        if (!k.startsWith(prefix)) continue;
        final rest = k.substring(prefix.length);
        final cut = rest.indexOf('/');
        if (cut >= 0) {
          final dir = '$prefix${rest.substring(0, cut)}';
          if (seen.add(dir)) {
            buffer.write('<D:response><D:href>${hrefOf(dir)}</D:href>'
                '<D:propstat><D:prop><D:resourcetype><D:collection/>'
                '</D:resourcetype></D:prop></D:propstat></D:response>');
          }
        } else {
          buffer.write('<D:response><D:href>${hrefOf(k)}</D:href>'
              '<D:propstat><D:prop><D:resourcetype/>'
              '</D:prop></D:propstat></D:response>');
        }
      }
      buffer.write('</D:multistatus>');
      return http.Response(buffer.toString(), 207);
    }
    if (req.method == 'GET') {
      final key = path.replaceFirst('/dav/', '');
      final body = objects[key];
      return body == null ? http.Response('', 404) : http.Response(body, 200);
    }
    if (req.method == 'PUT') {
      objects[path.replaceFirst('/dav/', '')] = req.body;
      return http.Response('', 201);
    }
    if (req.method == 'DELETE') {
      objects.remove(path.replaceFirst('/dav/', ''));
      return http.Response('', 204);
    }
    if (req.method == 'MKCOL') return http.Response('', 201);
    return http.Response('', 400);
  });

  Map<String, String> deviceSegments(String device) => {
    for (final e in objects.entries)
      if (e.key.startsWith('$syncRootDirName/$device/') &&
          e.key != '$syncRootDirName/$device/head.json')
        e.key: e.value,
  };
}

HistoryMerge rec(String id, int viewedAt, {String title = 't'}) => HistoryMerge(
  articleId: id,
  feedId: 'mf-9',
  title: title,
  link: 'https://e.com/$id',
  feedTitle: 'src',
  plainLower: title.toLowerCase(),
  viewedAt: viewedAt,
);

const dayMs = 24 * 3600 * 1000;
const now = 100 * dayMs;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  Future<void> until(Future<bool> Function() cond) async {
    for (var i = 0; i < 200; i++) {
      if (await cond()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('condition not met within timeout');
  }

  Future<AppDb> newDb({String device = 'dev-a', int days = 30}) async {
    final db = AppDb(NativeDatabase.memory());
    await db.writeSetting(HistorySyncEngine.deviceKey, device);
    await db.writeSetting(AppDb.historyRetentionDaysKey, '$days');
    return db;
  }

  S3HistorySyncClient s3(FakeBucket bucket) => S3HistorySyncClient(
    endpoint: 'http://127.0.0.1:1',
    region: '',
    bucket: 'b',
    accessKey: 'ak',
    secretKey: 'sk',
    client: bucket.s3Client(),
  );

  test('pure incremental: heads plus missing segments only, no listing',
      () async {
    final bucket = FakeBucket();
    final dbA = await newDb();
    final dbB = await newDb(device: 'dev-b');
    final engineA = HistorySyncEngine(dbA);
    final engineB = HistorySyncEngine(dbB);

    await dbA.mergeHistory([rec('mf-1', now - 100), rec('mf-2', now - 50)]);
    final first = await engineA.sync(s3(bucket), nowMs: now);
    expect(first.uploaded, 2);
    expect(bucket.deviceSegments('dev-a').length, 1);

    final boot = await engineB.sync(s3(bucket), nowMs: now);
    expect(boot.merged, 2);
    expect((await dbB.historyById('mf-1'))!.syncedAt, now - 100);

    bucket.log.clear();
    final idle = await engineB.sync(s3(bucket), nowMs: now);
    expect(idle.uploaded, 0);
    expect(idle.merged, 0);
    expect(bucket.log.where((l) => l.startsWith('GET')).length, 3);
    expect(bucket.log.where((l) => l.contains('list-type')).length, 1);
    expect(
      bucket.log.where((l) => RegExp(r'\d{12}\.json').hasMatch(l)),
      isEmpty,
    );
    expect(bucket.log.where((l) => l.startsWith('PUT')), isEmpty);

    await dbA.mergeHistory([rec('mf-3', now - 10)]);
    await engineA.sync(s3(bucket), nowMs: now);
    bucket.log.clear();
    final delta = await engineB.sync(s3(bucket), nowMs: now);
    expect(delta.merged, 1);
    expect(delta.baselines, 0);
    final segmentGets = bucket.log
        .where((l) => l.startsWith('GET') && RegExp(r'\d{12}\.json').hasMatch(l))
        .toList();
    expect(segmentGets.length, 1);
    expect(segmentGets.single, contains('/dev-a/000000000002.json'));
    final headGets = bucket.log
        .where((l) => l.startsWith('GET') && l.contains('head.json'))
        .toList();
    expect(headGets.length, 2);
    expect((await dbB.historyById('mf-3'))!.title, 't');
    await dbA.close();
    await dbB.close();
  });

  test('lww newer wins, tombstone deletes peer copy but not newer view',
      () async {
    final bucket = FakeBucket();
    final dbA = await newDb(days: 365);
    final dbB = await newDb(device: 'dev-b');
    final engineA = HistorySyncEngine(dbA);
    final engineB = HistorySyncEngine(dbB);
    HistorySyncClient mk() => s3(bucket);

    await dbA.mergeHistory([rec('mf-1', now - 100, title: 'old')]);
    await dbB.mergeHistory([
      rec('mf-1', now - 20, title: 'new'),
      rec('mf-7', now - 500),
    ]);
    await engineA.sync(mk(), nowMs: now);
    await engineB.sync(mk(), nowMs: now);
    await engineA.sync(mk(), nowMs: now);
    expect((await dbA.historyById('mf-1'))!.title, 'new');
    expect((await dbB.historyById('mf-1'))!.title, 'new');
    expect(await dbA.historyById('mf-7'), isNotNull);
    await engineB.sync(mk(), nowMs: now);
    await engineA.sync(mk(), nowMs: now);
    await engineB.sync(mk(), nowMs: now);
    expect((await dbB.historyById('mf-1'))!.viewedAt, now - 20);

    final later = now + 31 * dayMs;
    final expired = await engineB.sync(mk(), nowMs: later);
    expect(expired.expiredLocal, 2);
    expect(await dbB.historyById('mf-7'), isNull);
    expect(await dbB.historyById('mf-1'), isNull);
    final applied = await engineA.sync(mk(), nowMs: later);
    expect(applied.tombsRemoved, 2);
    expect(await dbA.historyById('mf-7'), isNull);
    expect(await dbA.historyById('mf-1'), isNull);
    await dbA.close();
    await dbB.close();
  });

  test('tombstone does not delete a newer local view on either device',
      () async {
    final bucket = FakeBucket();
    final dbA = await newDb();
    final dbB = await newDb(device: 'dev-b');
    final engineA = HistorySyncEngine(dbA);
    final engineB = HistorySyncEngine(dbB);
    HistorySyncClient mk() => s3(bucket);
    final now2 = now + 40 * dayMs;
    final later = now2 + 27 * dayMs;

    await dbB.mergeHistory([rec('mf-8', now2 - 4 * dayMs)]);
    await engineB.sync(mk(), nowMs: now2);
    final expired = await engineB.sync(mk(), nowMs: later);
    expect(expired.expiredLocal, 1);
    expect(await dbB.historyById('mf-8'), isNull);

    await dbA.mergeHistory([rec('mf-8', later - 10)]);
    final guarded = await engineA.sync(mk(), nowMs: later);
    expect(guarded.tombsRemoved, 0);
    expect(await dbA.historyById('mf-8'), isNotNull);
    await dbA.close();
    await dbB.close();
  });

  test('cloud retention deletes own expired segments, moves head base',
      () async {
    final bucket = FakeBucket();
    final db = await newDb(days: 1);
    final engine = HistorySyncEngine(db);
    await db.mergeHistory([rec('mf-1', now - 1000)]);
    await engine.sync(s3(bucket), nowMs: now);
    expect(bucket.deviceSegments('dev-a').length, 1);
    final result = await engine.sync(s3(bucket), nowMs: now + 2 * dayMs);
    expect(result.expiredLocal, 1);
    expect(result.expiredCloud, 1);
    expect(
      bucket.deviceSegments('dev-a').keys.single,
      '$syncRootDirName/dev-a/000000000002.json',
    );
    expect(bucket.deviceSegments('dev-a').values.single, contains('"d":['));
    final head = SyncHead.tryDecode(
      bucket.objects['$syncRootDirName/dev-a/head.json'],
    )!;
    expect(head.seq, 2);
    expect(head.base, 2);
    await db.close();
  });

  test('offline beyond window rebuilds from live segments', () async {
    final bucket = FakeBucket();
    final dbA = await newDb(days: 1);
    final dbB = await newDb(device: 'dev-b', days: 1);
    final engineA = HistorySyncEngine(dbA);
    final engineB = HistorySyncEngine(dbB);
    HistorySyncClient mk() => s3(bucket);

    await dbA.mergeHistory([rec('mf-1', now + 1 * dayMs - 1000)]);
    await engineA.sync(mk(), nowMs: now + 1 * dayMs);
    await engineB.sync(mk(), nowMs: now + 1 * dayMs);
    expect(await dbB.historyById('mf-1'), isNotNull);

    await dbA.mergeHistory([rec('mf-2', now + 2 * dayMs - 1000)]);
    await engineA.sync(mk(), nowMs: now + 2 * dayMs);
    await dbA.mergeHistory([rec('mf-3', now + 3 * dayMs - 1000)]);
    await engineA.sync(mk(), nowMs: now + 3 * dayMs);
    await dbA.mergeHistory([rec('mf-4', now + 4 * dayMs - 1000)]);
    await engineA.sync(mk(), nowMs: now + 4 * dayMs);

    final long = now + 6 * dayMs;
    final rebuilt = await engineB.sync(mk(), nowMs: long);
    expect(rebuilt.baselines, 1);
    expect(rebuilt.merged, 0);
    expect(await dbB.historyById('mf-1'), isNull);
    expect(await dbB.historyById('mf-4'), isNull);

    await dbA.mergeHistory([rec('mf-5', long - 100)]);
    await engineA.sync(mk(), nowMs: long);
    final caught = await engineB.sync(mk(), nowMs: long);
    expect(caught.baselines, 0);
    expect((await dbB.historyById('mf-5'))!.viewedAt, long - 100);
    await dbA.close();
    await dbB.close();
  });

  test('webdav transport: same incremental protocol end to end', () async {
    final bucket = FakeBucket();
    final dbA = await newDb();
    final dbB = await newDb(device: 'dev-b');
    HistorySyncClient mk() => WebDavHistorySyncClient(
      baseUrl: 'http://127.0.0.1:1/dav',
      username: 'u',
      password: 'p',
      client: bucket.webdavClient(),
    );
    await dbA.mergeHistory([rec('mf-1', now - 100)]);
    await HistorySyncEngine(dbA).sync(mk(), nowMs: now);
    bucket.log.clear();
    final boot = await HistorySyncEngine(dbB).sync(mk(), nowMs: now);
    expect(boot.merged, 1);
    expect(bucket.log.where((l) => l.startsWith('PROPFIND')).length, 1);
    await dbA.mergeHistory([rec('mf-2', now - 50)]);
    await HistorySyncEngine(dbA).sync(mk(), nowMs: now);
    bucket.log.clear();
    final delta = await HistorySyncEngine(dbB).sync(mk(), nowMs: now);
    expect(delta.merged, 1);
    expect(bucket.log.where((l) => l.startsWith('PROPFIND')).length, 1);
    expect(
      bucket.log.where((l) => RegExp(r'\d{12}\.json').hasMatch(l)).length,
      1,
    );
    await dbA.close();
    await dbB.close();
  });

  test('storage switch resets cursors and reuploads local baseline once',
      () async {
    final bucket = FakeBucket();
    final fresh = FakeBucket();
    final db = await newDb();
    final state = HistorySyncState(db);
    await state.init();
    await db.mergeHistory([rec('mf-1', DateTime.now().millisecondsSinceEpoch)]);
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    final first = await state.syncNow(httpClient: bucket.s3Client());
    expect(first!.uploaded, 1);
    expect(bucket.deviceSegments('dev-a').length, 1);

    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:2',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: fresh.s3Client(),
    );
    expect(await db.readSetting(HistorySyncEngine.cursorsKey), '');
    final again = await state.syncNow(httpClient: fresh.s3Client());
    expect(again!.uploaded, 1);
    expect(fresh.deviceSegments('dev-a').length, 1);
    final idle = await state.syncNow(httpClient: fresh.s3Client());
    expect(idle!.uploaded, 0);
    state.dispose();
    await db.close();
  });

  test('verify failure keeps previous config', () async {
    final bucket = FakeBucket();
    final db = await newDb();
    final state = HistorySyncState(db);
    await state.init();
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    final refusing = MockClient(
      (req) async => http.Response('<Error><Message>no</Message></Error>', 403),
    );
    await expectLater(
      state.saveConfig(
        provider: 's3',
        endpoint: 'http://127.0.0.1:9',
        bucket: 'other',
        accessKey: 'bad',
        secretKey: 'bad',
        httpClient: refusing,
      ),
      throwsA(isA<SyncFeedException>()),
    );
    expect(state.s3Endpoint, 'http://127.0.0.1:1');
    expect(state.s3Bucket, 'b');
    expect(await db.readSetting(HistorySyncState.s3BucketKey), 'b');
    state.dispose();
    await db.close();
  });

  test('head crash repair: manifest ahead of head rewrites head', () async {
    final bucket = FakeBucket();
    final db = await newDb();
    final engine = HistorySyncEngine(db);
    await db.mergeHistory([rec('mf-1', now - 100)]);
    await engine.sync(s3(bucket), nowMs: now);
    bucket.objects['$syncRootDirName/dev-a/head.json'] =
        const SyncHead(0, 0).encode();
    await db.mergeHistory([rec('mf-2', now - 50)]);
    final repaired = await engine.sync(s3(bucket), nowMs: now);
    expect(repaired.uploaded, 1);
    final head = SyncHead.tryDecode(
      bucket.objects['$syncRootDirName/dev-a/head.json'],
    )!;
    expect(head.seq, 2);
    expect(bucket.deviceSegments('dev-a').length, 2);
    await db.close();
  });

  test('head ahead with empty manifest rebuilds own segment manifest',
      () async {
    final bucket = FakeBucket();
    final db = await newDb();
    final engine = HistorySyncEngine(db);
    await db.mergeHistory([rec('mf-1', now - 100)]);
    await engine.sync(s3(bucket), nowMs: now);
    await db.writeSetting(HistorySyncEngine.ownSegmentsKey, '');
    bucket.log.clear();
    final result = await engine.sync(s3(bucket), nowMs: now + dayMs);
    expect(result.uploaded, 0);
    expect(bucket.log.where((l) => l.contains('list-type')), isNotEmpty);
    expect(
      await db.readSetting(HistorySyncEngine.ownSegmentsKey),
      contains('"s":1'),
    );
    await db.mergeHistory([rec('mf-2', now + dayMs - 50)]);
    final next = await engine.sync(s3(bucket), nowMs: now + dayMs);
    expect(next.uploaded, 1);
    final head = SyncHead.tryDecode(
      bucket.objects['$syncRootDirName/dev-a/head.json'],
    )!;
    expect(head.seq, 2);
    await db.close();
  });

  test('segment codec: parse filters expired records, keeps tombstones',
      () {
    final body = jsonEncode({
      'v': 1,
      'r': [
        {'a': 'mf-1', 'f': 'mf-9', 't': 'A', 'l': 'l', 's': 's', 'v': 100},
        {'a': 'mf-2', 't': 'B', 'v': 10},
        {'a': 'bogus', 't': 'C', 'v': 100},
      ],
      'd': [
        {'a': 'mf-3', 'v': 5, 'd': 6},
      ],
    });
    final payload = HistorySyncEngine.parseSegment(body, 50);
    expect(payload.records.single.articleId, 'mf-1');
    expect(payload.records.single.plainLower, 'a');
    expect(payload.records.single.syncedAt, 100);
    expect(payload.tombs.single.articleId, 'mf-3');
    expect(payload.tombs.single.deletedAt, 6);
  });

  Future<AppDb> credDb({
    String sessdata = '',
    int? at,
    String weibo = '',
    int? weiboAt,
  }) async {
    final db = await newDb();
    if (sessdata.isNotEmpty) {
      await db.writeSetting(CredentialSync.biliSessdataKey, sessdata);
    }
    if (at != null) {
      await db.writeSetting(CredentialSync.biliSessdataAtKey, '$at');
    }
    if (weibo.isNotEmpty) {
      await db.writeSetting(CredentialSync.weiboCookieKey, weibo);
    }
    if (weiboAt != null) {
      await db.writeSetting(CredentialSync.weiboCookieAtKey, '$weiboAt');
    }
    return db;
  }

  Map<String, dynamic> credRegister(FakeBucket bucket) =>
      jsonDecode(bucket.objects['$syncRootDirName/${CredentialSync.objectName}']!)
          as Map<String, dynamic>;

  test('credential sync: local login uploads register', () async {
    final db = await credDb(sessdata: 'SESS-L', at: now - 1000);
    final bucket = FakeBucket();
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final bili = (credRegister(bucket)['a'] as Map)['bili'] as Map;
    expect(bili['s'], 'SESS-L');
    expect(bili['t'], now - 1000);
    expect(credRegister(bucket)['device'], 'dev-a');
    await db.close();
  });

  test('credential sync: newer remote login applies locally', () async {
    final db = await credDb(sessdata: 'SESS-L', at: now - 5000);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'SESS-R', 't': now}},
      'device': 'dev-b',
    });
    final applied = <(String, int)>[];
    await CredentialSync(db, onBiliSessdata: (s, t) async {
      applied.add((s, t));
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.biliSessdataKey), 'SESS-R');
    expect(
      await db.readSetting(CredentialSync.biliSessdataAtKey),
      '$now',
    );
    expect(applied, [('SESS-R', now)]);
    await db.close();
  });

  test('credential sync: remote logout clears local login', () async {
    final db = await credDb(sessdata: 'SESS-L', at: now - 1000);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': '', 't': now}},
      'device': 'dev-b',
    });
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.biliSessdataKey), '');
    await db.close();
  });

  test('credential sync: local logout uploads empty register', () async {
    final db = await credDb(at: now);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'SESS-R', 't': now - 1000}},
      'device': 'dev-b',
    });
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final bili = (credRegister(bucket)['a'] as Map)['bili'] as Map;
    expect(bili['s'], '');
    expect(bili['t'], now);
    await db.close();
  });

  test('credential sync: legacy login without timestamp stamps now', () async {
    final db = await credDb(sessdata: 'SESS-L');
    final bucket = FakeBucket();
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.biliSessdataAtKey), '$now');
    final bili = (credRegister(bucket)['a'] as Map)['bili'] as Map;
    expect(bili['s'], 'SESS-L');
    expect(bili['t'], now);
    await db.close();
  });

  test('credential sync: same-ms tie breaks lexicographically', () async {
    final db = await credDb(sessdata: 'aaa', at: now);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'bbb', 't': now}},
      'device': 'dev-b',
    });
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.biliSessdataKey), 'bbb');

    final db2 = await credDb(sessdata: 'bbb', at: now);
    final bucket2 = FakeBucket();
    bucket2.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'aaa', 't': now}},
      'device': 'dev-b',
    });
    await CredentialSync(db2).sync(s3(bucket2), device: 'dev-a', nowMs: now);
    final bili = (credRegister(bucket2)['a'] as Map)['bili'] as Map;
    expect(bili['s'], 'bbb');
    await db.close();
    await db2.close();
  });

  test('credential sync: malformed remote treated as absent', () async {
    final db = await credDb(sessdata: 'SESS-L', at: now - 1000);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        'not-json';
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final bili = (credRegister(bucket)['a'] as Map)['bili'] as Map;
    expect(bili['s'], 'SESS-L');
    await db.close();
  });

  test('credential sync: webdav transport root object roundtrip', () async {
    final db = await credDb(sessdata: 'SESS-W', at: now - 1000);
    final bucket = FakeBucket();
    final client = WebDavHistorySyncClient(
      baseUrl: 'http://127.0.0.1:1/dav',
      username: 'u',
      password: 'p',
      client: bucket.webdavClient(),
    );
    await CredentialSync(db).sync(client, device: 'dev-a', nowMs: now);
    final bili = (credRegister(bucket)['a'] as Map)['bili'] as Map;
    expect(bili['s'], 'SESS-W');
    expect(
      await client.getRootObject(CredentialSync.objectName),
      bucket.objects['$syncRootDirName/${CredentialSync.objectName}'],
    );
    await db.close();
  });

  test('sync client: body stall after headers times out instead of hanging',
      () {
    fakeAsync((async) {
      final client = WebDavHistorySyncClient(
        baseUrl: 'http://127.0.0.1:1/dav',
        username: 'u',
        password: 'p',
        client: MockClient.streaming((req, body) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromFuture(
              Future<List<int>>.delayed(
                const Duration(seconds: 60),
                () => utf8.encode(''),
              ),
            ),
            207,
          );
        }),
      );
      Object? err;
      var done = false;
      client.getHead('dev-a').then((_) {
        done = true;
      }, onError: (Object e) {
        err = e;
      });
      async.elapse(const Duration(seconds: 31));
      expect(done, false);
      expect(err, isA<SyncFeedException>());
      expect((err as SyncFeedException).message, 'request timeout');
      client.close();
    });
  });

  test('credential sync rides the history sync cycle', () async {
    final db = await credDb(sessdata: 'SESS-L', at: now - 1000);
    final bucket = FakeBucket();
    final state = HistorySyncState(db);
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    final applied = <(String, int)>[];
    state.onBiliSessdata = (s, t) async => applied.add((s, t));
    await state.syncNow(httpClient: bucket.s3Client());
    expect(state.lastError, '');
    expect(credRegister(bucket)['device'], 'dev-a');
    expect(applied, isEmpty);

    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'SESS-R', 't': now + 1}},
      'device': 'dev-b',
    });
    await state.syncNow(httpClient: bucket.s3Client());
    expect(applied, [('SESS-R', now + 1)]);
    expect(await db.readSetting(CredentialSync.biliSessdataKey), 'SESS-R');
    state.dispose();
    await db.close();
  });

  test('credential sync: weibo upload preserves remote bili', () async {
    final db = await credDb(weibo: 'SUB-L', weiboAt: now);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'bili': {'s': 'SESS-R', 't': now - 1000}},
      'device': 'dev-b',
    });
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final a = credRegister(bucket)['a'] as Map;
    expect((a['weibo'] as Map)['s'], 'SUB-L');
    expect((a['weibo'] as Map)['t'], now);
    expect((a['bili'] as Map)['s'], 'SESS-R');
    expect((a['bili'] as Map)['t'], now - 1000);
    expect(await db.readSetting(CredentialSync.biliSessdataKey), 'SESS-R');
    await db.close();
  });

  test('credential sync: newer remote weibo applies with callback', () async {
    final db = await credDb(weibo: 'SUB-L', weiboAt: now - 5000);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'weibo': {'s': 'SUB-R', 't': now}},
      'device': 'dev-b',
    });
    final applied = <(String, int)>[];
    await CredentialSync(db, onWeiboCookie: (s, t) async {
      applied.add((s, t));
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.weiboCookieKey), 'SUB-R');
    expect(await db.readSetting(CredentialSync.weiboCookieAtKey), '$now');
    expect(applied, [('SUB-R', now)]);
    await db.close();
  });

  test('credential sync: remote weibo logout clears local', () async {
    final db = await credDb(weibo: 'SUB-L', weiboAt: now - 1000);
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'weibo': {'s': '', 't': now}},
      'device': 'dev-b',
    });
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.weiboCookieKey), '');
    await db.close();
  });

  test('credential sync: legacy weibo cookie stamps now', () async {
    final db = await credDb(weibo: 'SUB-L');
    final bucket = FakeBucket();
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.weiboCookieAtKey), '$now');
    final weibo = (credRegister(bucket)['a'] as Map)['weibo'] as Map;
    expect(weibo['s'], 'SUB-L');
    expect(weibo['t'], now);
    await db.close();
  });

  test('credential sync: weibo rides the history sync cycle', () async {
    final db = await credDb(weibo: 'SUB-L', weiboAt: now - 1000);
    final bucket = FakeBucket();
    final state = HistorySyncState(db);
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    final applied = <(String, int)>[];
    state.onWeiboCookie = (s, t) async => applied.add((s, t));
    await state.syncNow(httpClient: bucket.s3Client());
    expect(state.lastError, '');
    final weibo = (credRegister(bucket)['a'] as Map)['weibo'] as Map;
    expect(weibo['s'], 'SUB-L');
    expect(applied, isEmpty);

    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'weibo': {'s': 'SUB-R', 't': now + 1}},
      'device': 'dev-b',
    });
    await state.syncNow(httpClient: bucket.s3Client());
    expect(applied, [('SUB-R', now + 1)]);
    expect(await db.readSetting(CredentialSync.weiboCookieKey), 'SUB-R');
    state.dispose();
    await db.close();
  });

  Future<AppDb> mfDb({bool configured = true, int? at}) async {
    final db = await newDb();
    if (configured) {
      await db.writeSetting(CredentialSync.minifluxBaseUrlKey, 'http://old:18080');
      await db.writeSetting(CredentialSync.minifluxUsernameKey, 'u1');
      await db.writeSetting(CredentialSync.minifluxPasswordKey, 'p1');
    }
    if (at != null) {
      await db.writeSetting(CredentialSync.minifluxConfigAtKey, '$at');
    }
    return db;
  }

  const localPayload = '{"b":"http://old:18080","u":"u1","p":"p1"}';
  final remotePayload = CredentialSync.encodeMinifluxConfig(
    baseUrl: 'http://new:18080',
    username: 'u2',
    password: 'p2',
  );

  void putRemoteMiniflux(FakeBucket bucket, String payload, int at) {
    bucket.objects['$syncRootDirName/${CredentialSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'miniflux': {'s': payload, 't': at}},
      'device': 'dev-b',
    });
  }

  test('credential sync: miniflux config uploads register', () async {
    final db = await mfDb(at: now - 1000);
    final bucket = FakeBucket();
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final entry = (credRegister(bucket)['a'] as Map)['miniflux'] as Map;
    expect(entry['s'], localPayload);
    expect(entry['t'], now - 1000);
    await db.close();
  });

  test('credential sync: remote miniflux config applies to fresh device',
      () async {
    final db = await mfDb(configured: false);
    final bucket = FakeBucket();
    putRemoteMiniflux(bucket, remotePayload, now);
    final applied = <(String, int)>[];
    await CredentialSync(db, onMinifluxConfig: (v, t) async {
      applied.add((v, t));
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      await db.readSetting(CredentialSync.minifluxBaseUrlKey),
      'http://new:18080',
    );
    expect(await db.readSetting(CredentialSync.minifluxUsernameKey), 'u2');
    expect(await db.readSetting(CredentialSync.minifluxPasswordKey), 'p2');
    expect(await db.readSetting(CredentialSync.minifluxConfigAtKey), '$now');
    expect(applied, [(remotePayload, now)]);
    await db.close();
  });

  test('credential sync: newer local miniflux config wins', () async {
    final db = await mfDb(at: now);
    final bucket = FakeBucket();
    putRemoteMiniflux(bucket, remotePayload, now - 5000);
    final applied = <(String, int)>[];
    await CredentialSync(db, onMinifluxConfig: (v, t) async {
      applied.add((v, t));
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(applied, isEmpty);
    expect(
      await db.readSetting(CredentialSync.minifluxBaseUrlKey),
      'http://old:18080',
    );
    final entry = (credRegister(bucket)['a'] as Map)['miniflux'] as Map;
    expect(entry['s'], localPayload);
    expect(entry['t'], now);
    await db.close();
  });

  test('credential sync: legacy miniflux config stamps now', () async {
    final db = await mfDb();
    final bucket = FakeBucket();
    await CredentialSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(CredentialSync.minifluxConfigAtKey), '$now');
    final entry = (credRegister(bucket)['a'] as Map)['miniflux'] as Map;
    expect(entry['s'], localPayload);
    expect(entry['t'], now);
    await db.close();
  });

  test('credential sync: malformed miniflux remote ignored', () async {
    final db = await mfDb(at: now - 1000);
    final bucket = FakeBucket();
    for (final bad in [
      'garbage',
      '',
      jsonEncode({'b': 'x', 'u': 'y'}),
      jsonEncode({'b': '', 'u': 'y', 'p': 'z'}),
    ]) {
      putRemoteMiniflux(bucket, bad, now + 99999);
      final applied = <(String, int)>[];
      await CredentialSync(db, onMinifluxConfig: (v, t) async {
        applied.add((v, t));
      }).sync(s3(bucket), device: 'dev-a', nowMs: now);
      expect(applied, isEmpty);
      expect(
        await db.readSetting(CredentialSync.minifluxBaseUrlKey),
        'http://old:18080',
      );
      final entry = (credRegister(bucket)['a'] as Map)['miniflux'] as Map;
      expect(entry['s'], localPayload);
      expect(entry['t'], now - 1000);
    }
    await db.close();
  });

  test('unconfigured store syncs and adopts remote miniflux config',
      () async {
    final db = await newDb();
    final server = FakeMinifluxServer();
    final fid = server.addFeed(url: 'https://e.com/f');
    server.addEntry(feedId: fid, title: 'A');
    final bucket = FakeBucket();
    final s3Client = bucket.s3Client();
    final combined = MockClient((req) async {
      if (req.url.port == 1) {
        final copy = http.Request(req.method, req.url)
          ..headers.addAll(req.headers)
          ..bodyBytes = req.bodyBytes;
        return http.Response.fromStream(await s3Client.send(copy));
      }
      return server.handle(req);
    });
    final store = AppStore(db, httpClient: combined);
    await store.init();
    await store.historySync.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: s3Client,
    );
    putRemoteMiniflux(
      bucket,
      CredentialSync.encodeMinifluxConfig(
        baseUrl: 'http://fake',
        username: 'u',
        password: 'p',
      ),
      now,
    );
    expect(store.minifluxConfigured, isFalse);
    await store.refreshAll(manual: false);
    expect(store.minifluxConfigured, isTrue);
    expect(store.minifluxBaseUrl, 'http://fake');
    expect(await db.readSetting(AppStore.minifluxConfigAtKey), '$now');
    await until(() async => store.feeds.isNotEmpty);
    await until(() async => !store.refreshing);
    expect(store.feeds.single.title, '源');
    store.dispose();
    await db.close();
  });

  test('saveMinifluxConfig stamps configAt for cloud sync', () async {
    final db = await newDb();
    final server = FakeMinifluxServer();
    final store = AppStore(db, httpClient: MockClient(server.handle));
    await store.init();
    final before = DateTime.now().millisecondsSinceEpoch;
    await store.saveMinifluxConfig(
      baseUrl: 'http://fake',
      username: 'u',
      password: 'p',
      httpClient: MockClient(server.handle),
    );
    final at =
        int.tryParse(await db.readSetting(AppStore.minifluxConfigAtKey) ?? '') ??
            0;
    expect(at, greaterThanOrEqualTo(before));
    await until(() async => !store.refreshing);
    store.dispose();
    await db.close();
  });

  Future<AppDb> volDb(
    Map<String, double> volumes,
    Map<String, int> stamps,
  ) async {
    final db = await newDb();
    if (volumes.isNotEmpty) {
      await db.writeSetting(AuthorVolumeSync.volumesKey, jsonEncode(volumes));
      await db.writeSetting(AuthorVolumeSync.stampsKey, jsonEncode(stamps));
    }
    return db;
  }

  Map<String, dynamic> volRegister(FakeBucket bucket) =>
      jsonDecode(
        bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}']!,
      ) as Map<String, dynamic>;

  test('author volume sync: local records upload', () async {
    final db = await volDb({'A': 0.5}, {'A': now - 1000});
    final bucket = FakeBucket();
    await AuthorVolumeSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final a = (volRegister(bucket)['a'] as Map)['A'] as Map;
    expect(a['g'], 0.5);
    expect(a['t'], now - 1000);
    expect(volRegister(bucket)['device'], 'dev-a');
    await db.close();
  });

  test('author volume sync: newer remote applies with callback', () async {
    final db = await volDb({'A': 0.5}, {'A': now - 5000});
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'A': {'g': 2.0, 't': now}},
      'device': 'dev-b',
    });
    Map<String, double>? appliedV;
    Map<String, int>? appliedT;
    await AuthorVolumeSync(db, onApplied: (v, t) async {
      appliedV = v;
      appliedT = t;
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      AuthorVolumeSync.decodeVolumes(
        await db.readSetting(AuthorVolumeSync.volumesKey),
      ),
      {'A': 2.0},
    );
    expect(
      AuthorVolumeSync.decodeStamps(
        await db.readSetting(AuthorVolumeSync.stampsKey),
      ),
      {'A': now},
    );
    expect(appliedV, {'A': 2.0});
    expect(appliedT, {'A': now});
    await db.close();
  });

  test('author volume sync: upload preserves remote-only authors', () async {
    final db = await volDb({'A': 0.5}, {'A': now});
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'B': {'g': 0.8, 't': now - 1000}},
      'device': 'dev-b',
    });
    await AuthorVolumeSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final a = volRegister(bucket)['a'] as Map;
    expect(a.keys.toSet(), {'A', 'B'});
    expect((a['A'] as Map)['g'], 0.5);
    expect((a['B'] as Map)['g'], 0.8);
    expect(
      AuthorVolumeSync.decodeVolumes(
        await db.readSetting(AuthorVolumeSync.volumesKey),
      ),
      {'A': 0.5, 'B': 0.8},
    );
    await db.close();
  });

  test('author volume sync: same-ms tie breaks lexicographically', () async {
    final db = await volDb({'A': 0.4}, {'A': now});
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'A': {'g': 0.8, 't': now}},
      'device': 'dev-b',
    });
    await AuthorVolumeSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      AuthorVolumeSync.decodeVolumes(
        await db.readSetting(AuthorVolumeSync.volumesKey),
      ),
      {'A': 0.8},
    );

    final db2 = await volDb({'A': 0.8}, {'A': now});
    final bucket2 = FakeBucket();
    bucket2.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'A': {'g': 0.4, 't': now}},
      'device': 'dev-b',
    });
    await AuthorVolumeSync(db2).sync(s3(bucket2), device: 'dev-a', nowMs: now);
    expect((volRegister(bucket2)['a'] as Map)['A'], {'g': 0.8, 't': now});
    await db.close();
    await db2.close();
  });

  test('author volume sync: malformed remote treated as absent', () async {
    final db = await volDb({'A': 0.5}, {'A': now - 1000});
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        'not json';
    await AuthorVolumeSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((volRegister(bucket)['a'] as Map).keys, ['A']);

    final db2 = await volDb({'A': 0.5}, {'A': now - 1000});
    final bucket2 = FakeBucket();
    bucket2.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {
        'A': {'g': 0, 't': now},
        'B': {'g': 'x', 't': now},
      },
      'device': 'dev-b',
    });
    await AuthorVolumeSync(db2).sync(s3(bucket2), device: 'dev-a', nowMs: now);
    final a = volRegister(bucket2)['a'] as Map;
    expect(a.keys, ['A']);
    expect((a['A'] as Map)['g'], 0.5);
    await db.close();
    await db2.close();
  });

  test('author volume sync rides the history sync cycle', () async {
    final db = await volDb({'A': 0.5}, {'A': now - 1000});
    final bucket = FakeBucket();
    final state = HistorySyncState(db);
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    Map<String, double>? appliedV;
    state.onAuthorVolumes = (v, t) async => appliedV = v;
    await state.syncNow(httpClient: bucket.s3Client());
    expect(state.lastError, '');
    expect(volRegister(bucket)['device'], 'dev-a');
    expect(appliedV, isNull);

    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'A': {'g': 1.5, 't': now + 1}},
      'device': 'dev-b',
    });
    await state.syncNow(httpClient: bucket.s3Client());
    expect(appliedV, {'A': 1.5});
    expect(
      AuthorVolumeSync.decodeVolumes(
        await db.readSetting(AuthorVolumeSync.volumesKey),
      ),
      {'A': 1.5},
    );
    state.dispose();
    await db.close();
  });

  test('author volume store records survive restart and clamp', () async {
    final db = await newDb();
    final store = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store.init();
    await store.setVideoVolume(1.5, author: 'A');
    await store.setVideoVolume(0, author: 'A');
    expect(store.authorVolume('A'), 1.5);
    await store.setVideoVolume(1.5);
    expect(store.authorVolumes.keys, ['A']);
    expect(store.authorVolume(''), isNull);
    final store2 = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store2.init();
    expect(store2.authorVolume('A'), 1.5);
    expect(store2.authorVolumesAt['A'], isNotNull);
    await store2.applySyncedAuthorVolumes({'A': 9.0}, {'A': now});
    expect(store2.authorVolume('A'), videoVolumeMax);
    store.dispose();
    store2.dispose();
    await db.close();
  });

  test('feed volume sync: local records upload beside remote authors', () async {
    final db = await volDb({'A': 0.5}, {'A': now - 1000});
    await db.writeSetting(
      AuthorVolumeSync.feedVolumesKey,
      jsonEncode({'7': 1.4}),
    );
    await db.writeSetting(
      AuthorVolumeSync.feedStampsKey,
      jsonEncode({'7': now - 500}),
    );
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {'B': {'g': 0.8, 't': now - 2000}},
      'device': 'dev-b',
    });
    await AuthorVolumeSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final register = volRegister(bucket);
    expect((register['a'] as Map).keys.toSet(), {'A', 'B'});
    expect((register['f'] as Map)['7'], {'g': 1.4, 't': now - 500});
    await db.close();
  });

  test('feed volume sync: newer remote applies with callback', () async {
    final db = await volDb({}, {});
    await db.writeSetting(
      AuthorVolumeSync.feedVolumesKey,
      jsonEncode({'7': 1.2}),
    );
    await db.writeSetting(
      AuthorVolumeSync.feedStampsKey,
      jsonEncode({'7': now - 5000}),
    );
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${AuthorVolumeSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'f': {'7': {'g': 2.2, 't': now}},
      'device': 'dev-b',
    });
    Map<String, double>? appliedV;
    Map<String, int>? appliedT;
    await AuthorVolumeSync(db, onFeedApplied: (v, t) async {
      appliedV = v;
      appliedT = t;
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      AuthorVolumeSync.decodeVolumes(
        await db.readSetting(AuthorVolumeSync.feedVolumesKey),
        label: '源',
      ),
      {'7': 2.2},
    );
    expect(appliedV, {'7': 2.2});
    expect(appliedT, {'7': now});
    await db.close();
  });

  test('feed volume store records survive restart, clamp, author wins', () async {
    final db = await newDb();
    final store = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store.init();
    await store.setVideoVolume(1.5, feedServerId: 7);
    await store.setVideoVolume(0, feedServerId: 7);
    expect(store.feedVolume(7), 1.5);
    expect(store.rememberedVolume(feedServerId: 7), 1.5);
    await store.setVideoVolume(1.4, author: 'A');
    expect(store.rememberedVolume(author: 'A', feedServerId: 7), 1.4);
    expect(store.rememberedVolume(feedServerId: 7), 1.5);
    expect(store.rememberedVolume(author: 'Z', feedServerId: 9), isNull);
    expect(store.feedVolume(0), isNull);
    final store2 = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store2.init();
    expect(store2.feedVolume(7), 1.5);
    expect(store2.feedVolumesAt['7'], isNotNull);
    await store2.applySyncedFeedVolumes({'7': 9.0}, {'7': now});
    expect(store2.feedVolume(7), videoVolumeMax);
    store.dispose();
    store2.dispose();
    await db.close();
  });

  Future<AppDb> filterDb({
    List<String> global = const [],
    int globalAt = 0,
    Map<String, List<String>> feeds = const {},
    Map<String, int> feedStamps = const {},
  }) async {
    final db = await newDb();
    if (global.isNotEmpty || globalAt > 0) {
      await db.writeSetting(FilterSync.keywordsKey, jsonEncode(global));
      await db.writeSetting(FilterSync.keywordsAtKey, '$globalAt');
    }
    if (feeds.isNotEmpty) {
      await db.writeSetting(FilterSync.feedKeywordsKey, jsonEncode(feeds));
      await db.writeSetting(
        FilterSync.feedKeywordsAtKey,
        jsonEncode(feedStamps),
      );
    }
    return db;
  }

  Map<String, dynamic> filterRegister(FakeBucket bucket) =>
      jsonDecode(
        bucket.objects['$syncRootDirName/${FilterSync.objectName}']!,
      ) as Map<String, dynamic>;

  void putRemoteFilters(FakeBucket bucket, Object payload) {
    bucket.objects['$syncRootDirName/${FilterSync.objectName}'] =
        jsonEncode(payload);
  }

  test('filter sync: local global and feed rules upload', () async {
    final db = await filterDb(
      global: ['广告'],
      globalAt: now - 1000,
      feeds: {'7': ['恰饭']},
      feedStamps: {'7': now - 500},
    );
    final bucket = FakeBucket();
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final reg = filterRegister(bucket);
    expect((reg['g'] as Map)['k'], ['广告']);
    expect((reg['g'] as Map)['t'], now - 1000);
    expect(((reg['f'] as Map)['7'] as Map)['k'], ['恰饭']);
    expect(reg['device'], 'dev-a');
    await db.close();
  });

  test('filter sync: newer remote applies with callback', () async {
    final db = await filterDb(global: ['广告'], globalAt: now - 5000);
    final bucket = FakeBucket();
    putRemoteFilters(bucket, {
      'v': 1,
      'g': {'k': ['推广'], 't': now},
      'f': {'9': {'k': ['软广'], 't': now}},
      'device': 'dev-b',
    });
    List<String>? appliedGlobal;
    Map<String, List<String>>? appliedFeeds;
    await FilterSync(db, onApplied: (g, f) async {
      appliedGlobal = g;
      appliedFeeds = f;
    }).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      decodeKeywords(await db.readSetting(FilterSync.keywordsKey)),
      ['推广'],
    );
    expect(appliedGlobal, ['推广']);
    expect(appliedFeeds, {'9': ['软广']});
    expect(
      FilterSync.decodeStamps(await db.readSetting(FilterSync.feedKeywordsAtKey)),
      {'9': now},
    );
    await db.close();
  });

  test('filter sync: upload preserves remote-only feed rules', () async {
    final db = await filterDb(feeds: {'7': ['恰饭']}, feedStamps: {'7': now});
    final bucket = FakeBucket();
    putRemoteFilters(bucket, {
      'v': 1,
      'f': {'9': {'k': ['软广'], 't': now - 1000}},
      'device': 'dev-b',
    });
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final f = filterRegister(bucket)['f'] as Map;
    expect(f.keys.toSet(), {'7', '9'});
    expect(
      decodeFeedKeywords(await db.readSetting(FilterSync.feedKeywordsKey)),
      {'7': ['恰饭'], '9': ['软广']},
    );
    await db.close();
  });

  test('filter sync: same-ms tie breaks lexicographically', () async {
    final db = await filterDb(global: ['a'], globalAt: now);
    final bucket = FakeBucket();
    putRemoteFilters(bucket, {
      'v': 1,
      'g': {'k': ['b'], 't': now},
      'device': 'dev-b',
    });
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(decodeKeywords(await db.readSetting(FilterSync.keywordsKey)), ['b']);

    final db2 = await filterDb(global: ['b'], globalAt: now);
    final bucket2 = FakeBucket();
    putRemoteFilters(bucket2, {
      'v': 1,
      'g': {'k': ['a'], 't': now},
      'device': 'dev-b',
    });
    await FilterSync(db2).sync(s3(bucket2), device: 'dev-a', nowMs: now);
    expect(decodeKeywords(await db2.readSetting(FilterSync.keywordsKey)), ['b']);
    expect((filterRegister(bucket2)['g'] as Map)['k'], ['b']);
    await db.close();
    await db2.close();
  });

  test('filter sync: cleared list propagates to the other device', () async {
    final db = await filterDb(global: [], globalAt: now);
    final bucket = FakeBucket();
    putRemoteFilters(bucket, {
      'v': 1,
      'g': {'k': ['广告'], 't': now - 1000},
      'device': 'dev-b',
    });
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((filterRegister(bucket)['g'] as Map)['k'], isEmpty);

    final db2 = await filterDb(global: ['广告'], globalAt: now - 1000);
    await FilterSync(db2).sync(s3(bucket), device: 'dev-b', nowMs: now);
    expect(decodeKeywords(await db2.readSetting(FilterSync.keywordsKey)), isEmpty);
    await db.close();
    await db2.close();
  });

  test('filter sync: existing rules migrate a stamp on first sync', () async {
    final db = await filterDb(global: ['广告']);
    final bucket = FakeBucket();
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(await db.readSetting(FilterSync.keywordsAtKey), '$now');
    expect((filterRegister(bucket)['g'] as Map)['t'], now);
    await db.close();
  });

  test('filter sync: malformed remote rule is ignored', () async {
    final db = await filterDb(global: ['广告'], globalAt: now);
    final bucket = FakeBucket();
    putRemoteFilters(bucket, {
      'v': 1,
      'g': {'k': 'not-a-list', 't': now + 1000},
      'device': 'dev-b',
    });
    await FilterSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      decodeKeywords(await db.readSetting(FilterSync.keywordsKey)),
      ['广告'],
    );
    await db.close();
  });

  test('filter sync rides the history sync cycle', () async {
    final db = await filterDb(global: ['广告'], globalAt: now - 1000);
    final bucket = FakeBucket();
    final state = HistorySyncState(db);
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    List<String>? applied;
    state.onFilters = (g, f) async => applied = g;
    await state.syncNow(httpClient: bucket.s3Client());
    expect(state.lastError, '');
    expect((filterRegister(bucket)['g'] as Map)['k'], ['广告']);
    expect(applied, isNull);

    putRemoteFilters(bucket, {
      'v': 1,
      'g': {'k': ['推广', '软广'], 't': now + 1},
      'device': 'dev-b',
    });
    await state.syncNow(httpClient: bucket.s3Client());
    expect(applied, ['推广', '软广']);
    expect(
      decodeKeywords(await db.readSetting(FilterSync.keywordsKey)),
      ['推广', '软广'],
    );
    state.dispose();
    await db.close();
  });

  Future<AppDb> progDb(Map<String, VideoProgressEntry> entries) async {
    final db = await newDb();
    if (entries.isNotEmpty) {
      await db.writeSetting(
        VideoProgressSync.progressKey,
        VideoProgressSync.encodeEntries(entries),
      );
    }
    return db;
  }

  Map<String, dynamic> progRegister(FakeBucket bucket) =>
      jsonDecode(
        bucket.objects['$syncRootDirName/${VideoProgressSync.objectName}']!,
      ) as Map<String, dynamic>;

  void putRemoteProgress(
    FakeBucket bucket,
    Map<String, VideoProgressEntry> entries,
  ) {
    bucket.objects['$syncRootDirName/${VideoProgressSync.objectName}'] =
        jsonEncode({
      'v': 1,
      'a': {for (final e in entries.entries) e.key: e.value.toJson()},
      'device': 'dev-b',
    });
  }

  const longMs = 11 * 60 * 1000;
  const midMs = 5 * 60 * 1000;

  test('video progress sync: long videos upload, mid ones stay local',
      () async {
    final db = await progDb({
      'weibo:long': VideoProgressEntry(60000, longMs, now - 1000),
      'weibo:mid': VideoProgressEntry(30000, midMs, now - 1000),
    });
    final bucket = FakeBucket();
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((progRegister(bucket)['a'] as Map).keys, ['weibo:long']);
    final local = VideoProgressSync.decodeEntries(
      await db.readSetting(VideoProgressSync.progressKey),
    );
    expect(local.keys.toSet(), {'weibo:long', 'weibo:mid'});
    await db.close();
  });

  test('video progress sync: remote applies with callback', () async {
    final db = await progDb({});
    final bucket = FakeBucket();
    putRemoteProgress(bucket, {
      'weibo:long': VideoProgressEntry(120000, longMs, now),
    });
    Map<String, VideoProgressEntry>? applied;
    await VideoProgressSync(db, onApplied: (e) async => applied = e)
        .sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(applied, isNotNull);
    expect(applied!['weibo:long']!.positionMs, 120000);
    final local = VideoProgressSync.decodeEntries(
      await db.readSetting(VideoProgressSync.progressKey),
    );
    expect(local['weibo:long']!.positionMs, 120000);
    await db.close();
  });

  test('video progress sync: newer local wins and uploads', () async {
    final db = await progDb({
      'weibo:long': VideoProgressEntry(90000, longMs, now - 1000),
    });
    final bucket = FakeBucket();
    putRemoteProgress(bucket, {
      'weibo:long': VideoProgressEntry(10000, longMs, now - 5000),
    });
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((progRegister(bucket)['a'] as Map)['weibo:long'], {
      'p': 90000,
      'd': longMs,
      't': now - 1000,
    });
    await db.close();
  });

  test('video progress sync: same-ms tie breaks lexicographically', () async {
    final db = await progDb({
      'weibo:long': VideoProgressEntry(100000, longMs, now),
    });
    final bucket = FakeBucket();
    putRemoteProgress(bucket, {
      'weibo:long': VideoProgressEntry(200000, longMs, now),
    });
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect(
      VideoProgressSync.decodeEntries(
        await db.readSetting(VideoProgressSync.progressKey),
      )['weibo:long']!.positionMs,
      200000,
    );
    await db.close();

    final db2 = await progDb({
      'weibo:long': VideoProgressEntry(200000, longMs, now),
    });
    final bucket2 = FakeBucket();
    putRemoteProgress(bucket2, {
      'weibo:long': VideoProgressEntry(100000, longMs, now),
    });
    await VideoProgressSync(db2).sync(s3(bucket2), device: 'dev-a', nowMs: now);
    expect((progRegister(bucket2)['a'] as Map)['weibo:long']['p'], 200000);
    await db2.close();
  });

  test('video progress sync: ended tombstone zeroes remote position',
      () async {
    final db = await progDb({
      'weibo:long': VideoProgressEntry(0, longMs, now),
    });
    final bucket = FakeBucket();
    putRemoteProgress(bucket, {
      'weibo:long': VideoProgressEntry(120000, longMs, now - 5000),
    });
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((progRegister(bucket)['a'] as Map)['weibo:long']['p'], 0);
    final local = VideoProgressSync.decodeEntries(
      await db.readSetting(VideoProgressSync.progressKey),
    );
    expect(local['weibo:long']!.positionMs, 0);
    await db.close();
  });

  test('video progress sync: expired entries swept and pruned from cloud',
      () async {
    final db = await progDb({
      'weibo:fresh': VideoProgressEntry(60000, longMs, now - 1000),
      'weibo:stale': VideoProgressEntry(60000, longMs, now - 8 * dayMs),
    });
    final bucket = FakeBucket();
    putRemoteProgress(bucket, {
      'weibo:gone': VideoProgressEntry(60000, longMs, now - 8 * dayMs),
    });
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    final local = VideoProgressSync.decodeEntries(
      await db.readSetting(VideoProgressSync.progressKey),
    );
    expect(local.keys, ['weibo:fresh']);
    expect((progRegister(bucket)['a'] as Map).keys, ['weibo:fresh']);
    await db.close();
  });

  test('video progress sync: malformed remote treated as absent', () async {
    final db = await progDb({
      'weibo:long': VideoProgressEntry(60000, longMs, now - 1000),
    });
    final bucket = FakeBucket();
    bucket.objects['$syncRootDirName/${VideoProgressSync.objectName}'] =
        'not json';
    await VideoProgressSync(db).sync(s3(bucket), device: 'dev-a', nowMs: now);
    expect((progRegister(bucket)['a'] as Map).keys, ['weibo:long']);
    await db.close();
  });

  test('video progress sync rides the history sync cycle', () async {
    final db = await newDb();
    final bucket = FakeBucket();
    final state = HistorySyncState(db);
    await state.init();
    await state.saveConfig(
      provider: 's3',
      endpoint: 'http://127.0.0.1:1',
      bucket: 'b',
      accessKey: 'ak',
      secretKey: 'sk',
      httpClient: bucket.s3Client(),
    );
    putRemoteProgress(bucket, {
      'weibo:long': VideoProgressEntry(
        120000,
        longMs,
        DateTime.now().millisecondsSinceEpoch,
      ),
    });
    Map<String, VideoProgressEntry>? applied;
    state.onVideoProgress = (e) async => applied = e;
    await state.syncNow(httpClient: bucket.s3Client());
    expect(state.lastError, '');
    expect(applied, isNotNull);
    expect(applied!['weibo:long']!.positionMs, 120000);
    state.dispose();
    await db.close();
  });

  test('video progress store: thresholds, restart, reset and expiry',
      () async {
    final db = await newDb();
    final store = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store.init();
    await store.rememberVideoProgress(
      'weibo:short',
      positionMs: 30000,
      durationMs: 90 * 1000,
    );
    expect(store.videoProgress.containsKey('weibo:short'), isFalse);
    await store.rememberVideoProgress(
      'weibo:long',
      positionMs: 60000,
      durationMs: longMs,
    );
    expect(store.videoResumePositionMs('weibo:long'), 60000);
    final store2 = AppStore(
      db,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store2.init();
    expect(store2.videoResumePositionMs('weibo:long'), 60000);
    await store2.resetVideoProgress('weibo:long', durationMs: longMs);
    expect(store2.videoResumePositionMs('weibo:long'), isNull);
    expect(store2.videoProgress['weibo:long']!.positionMs, 0);
    store.dispose();
    store2.dispose();
    await db.close();

    final db3 = await progDb({
      'weibo:old': VideoProgressEntry(
        60000,
        longMs,
        DateTime.now().millisecondsSinceEpoch - 8 * dayMs,
      ),
    });
    final store3 = AppStore(
      db3,
      httpClient: MockClient((_) async => http.Response('', 404)),
    );
    await store3.init();
    expect(store3.videoProgress.containsKey('weibo:old'), isFalse);
    expect(
      VideoProgressSync.decodeEntries(
        await db3.readSetting(VideoProgressSync.progressKey),
      ),
      isEmpty,
    );
    store3.dispose();
    await db3.close();
  });

}
