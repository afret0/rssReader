import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../data/app_db.dart';
import '../data/sync_client.dart';
import '../data/sync_engine.dart';
import '../data/sync_model.dart';

typedef PrefsRead = Future<String?> Function(String key);
typedef PrefsWrite = Future<void> Function(String key, String value);

class SyncState extends ChangeNotifier {
  final PrefsRead read;
  final PrefsWrite write;
  final AppDb db;
  static const _uuid = Uuid();

  static const providerKey = 'sync.provider';
  static const s3EndpointKey = 'sync.s3.endpoint';
  static const s3RegionKey = 'sync.s3.region';
  static const s3BucketKey = 'sync.s3.bucket';
  static const s3AccessKeyKey = 'sync.s3.accessKey';
  static const s3SecretKeyKey = 'sync.s3.secretKey';
  static const webdavUrlKey = 'sync.webdav.url';
  static const webdavUserKey = 'sync.webdav.user';
  static const webdavPassKey = 'sync.webdav.pass';
  static const deviceKey = 'sync.device';
  static const lastOkAtKey = 'sync.lastOkAt';
  static const lastErrorKey = 'sync.lastError';

  String provider = '';
  String s3Endpoint = '';
  String s3Region = '';
  String s3Bucket = '';
  String s3AccessKey = '';
  String s3SecretKey = '';
  String webdavUrl = '';
  String webdavUser = '';
  String webdavPass = '';
  String device = '';
  int lastOkAt = 0;
  String lastError = '';
  bool syncing = false;

  Future<void>? _inFlight;

  SyncState({required this.read, required this.write, required this.db});

  bool get enabled => provider.isNotEmpty;

  Future<void> init() async {
    provider = await read(providerKey) ?? '';
    if (provider != 's3' && provider != 'webdav') provider = '';
    s3Endpoint = await read(s3EndpointKey) ?? '';
    s3Region = await read(s3RegionKey) ?? '';
    s3Bucket = await read(s3BucketKey) ?? '';
    s3AccessKey = await read(s3AccessKeyKey) ?? '';
    s3SecretKey = await read(s3SecretKeyKey) ?? '';
    webdavUrl = await read(webdavUrlKey) ?? '';
    webdavUser = await read(webdavUserKey) ?? '';
    webdavPass = await read(webdavPassKey) ?? '';
    device = await read(deviceKey) ?? '';
    if (device.isEmpty) {
      device = _uuid.v4();
      await write(deviceKey, device);
    }
    lastOkAt = int.tryParse(await read(lastOkAtKey) ?? '') ?? 0;
    lastError = await read(lastErrorKey) ?? '';
    notifyListeners();
  }

  SyncClient buildClient({http.Client? httpClient}) {
    switch (provider) {
      case 's3':
        return S3SyncClient(
          endpoint: s3Endpoint,
          region: s3Region,
          bucket: s3Bucket,
          accessKey: s3AccessKey,
          secretKey: s3SecretKey,
          client: httpClient,
        );
      case 'webdav':
        return WebDavSyncClient(
          baseUrl: webdavUrl,
          username: webdavUser,
          password: webdavPass,
          client: httpClient,
        );
      default:
        throw SyncFeedException('sync is not configured');
    }
  }

  Future<void> saveConfig({
    required String provider,
    String endpoint = '',
    String region = '',
    String bucket = '',
    String accessKey = '',
    String secretKey = '',
    String webdavUrl = '',
    String webdavUser = '',
    String webdavPass = '',
    http.Client? httpClient,
  }) async {
    if (provider != 's3' && provider != 'webdav' && provider.isNotEmpty) {
      throw SyncFeedException('unknown sync provider');
    }
    final prev = this.provider;
    this.provider = provider;
    try {
      if (provider.isNotEmpty) {
        final SyncClient client = provider == 's3'
            ? S3SyncClient(
                endpoint: endpoint,
                region: region,
                bucket: bucket,
                accessKey: accessKey.trim(),
                secretKey: secretKey.trim(),
                client: httpClient,
              )
            : WebDavSyncClient(
                baseUrl: webdavUrl,
                username: webdavUser.trim(),
                password: webdavPass,
                client: httpClient,
              );
        try {
          await client.verify();
        } finally {
          if (httpClient == null) client.close();
        }
      }
    } catch (_) {
      this.provider = prev;
      rethrow;
    }
    s3Endpoint = endpoint.trim();
    s3Region = region.trim();
    s3Bucket = bucket.trim();
    s3AccessKey = accessKey.trim();
    s3SecretKey = secretKey.trim();
    this.webdavUrl = webdavUrl.trim();
    this.webdavUser = webdavUser.trim();
    this.webdavPass = webdavPass;
    await write(providerKey, provider);
    await write(s3EndpointKey, s3Endpoint);
    await write(s3RegionKey, s3Region);
    await write(s3BucketKey, s3Bucket);
    await write(s3AccessKeyKey, s3AccessKey);
    await write(s3SecretKeyKey, s3SecretKey);
    await write(webdavUrlKey, this.webdavUrl);
    await write(webdavUserKey, this.webdavUser);
    await write(webdavPassKey, webdavPass);
    if (provider.isEmpty) {
      lastError = '';
      await write(lastErrorKey, '');
    }
    debugPrint('done, 云同步配置已保存, provider: $provider');
    notifyListeners();
  }

  Future<SyncResult?> syncNow({http.Client? httpClient}) {
    if (_inFlight != null) {
      debugPrint('skip, 云同步已在进行中');
      return Future.value(null);
    }
    if (!enabled) {
      debugPrint('skip, 云同步未启用');
      return Future.value(null);
    }
    final task = _run(httpClient);
    _inFlight = task;
    return task.whenComplete(() => _inFlight = null);
  }

  Future<SyncResult?> _run(http.Client? httpClient) async {
    syncing = true;
    notifyListeners();
    SyncClient? client;
    try {
      client = buildClient(httpClient: httpClient);
      final engine = SyncEngine(db, device: device);
      final result = await engine.sync(client);
      lastOkAt = DateTime.now().millisecondsSinceEpoch;
      lastError = '';
      await write(lastOkAtKey, '$lastOkAt');
      await write(lastErrorKey, '');
      return result;
    } catch (e) {
      lastError = '$e';
      await write(lastErrorKey, lastError);
      debugPrint('fail, 云同步失败, provider: $provider, err: $e');
      return null;
    } finally {
      if (httpClient == null) client?.close();
      syncing = false;
      notifyListeners();
    }
  }
}
