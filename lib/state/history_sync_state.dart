import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../data/app_db.dart';
import '../data/author_volume_sync.dart';
import '../data/credential_sync.dart';
import '../data/filter_sync.dart';
import '../data/sync_client.dart';
import '../data/sync_engine.dart';
import '../data/video_progress_sync.dart';

class HistorySyncState extends ChangeNotifier {
  final AppDb db;
  Future<void> Function(String sessdata, int updatedAt)? onBiliSessdata;
  Future<void> Function(String cookie, int updatedAt)? onWeiboCookie;
  Future<void> Function(String config, int updatedAt)? onMinifluxConfig;
  AuthorVolumeApply? onAuthorVolumes;
  AuthorVolumeApply? onFeedVolumes;
  VideoProgressApply? onVideoProgress;
  FilterApply? onFilters;

  static const providerKey = 'sync.provider';
  static const s3EndpointKey = 'sync.s3.endpoint';
  static const s3RegionKey = 'sync.s3.region';
  static const s3BucketKey = 'sync.s3.bucket';
  static const s3AccessKeyKey = 'sync.s3.accessKey';
  static const s3SecretKeyKey = 'sync.s3.secretKey';
  static const webdavUrlKey = 'sync.webdav.url';
  static const webdavUserKey = 'sync.webdav.user';
  static const webdavPassKey = 'sync.webdav.pass';
  static const lastOkAtKey = 'sync.lastOkAt';
  static const lastErrorKey = 'sync.lastError';
  static const storageEpochKey = 'sync.history.storageEpoch';

  String provider = '';
  String s3Endpoint = '';
  String s3Region = '';
  String s3Bucket = '';
  String s3AccessKey = '';
  String s3SecretKey = '';
  String webdavUrl = '';
  String webdavUser = '';
  String webdavPass = '';
  int lastOkAt = 0;
  String lastError = '';
  bool syncing = false;

  Future<HistorySyncResult?>? _inFlight;
  bool _disposed = false;

  HistorySyncState(this.db);

  bool get enabled => provider == 's3' || provider == 'webdav';

  Future<void> init() async {
    provider = await db.readSetting(providerKey) ?? '';
    if (provider != 's3' && provider != 'webdav') provider = '';
    s3Endpoint = await db.readSetting(s3EndpointKey) ?? '';
    s3Region = await db.readSetting(s3RegionKey) ?? '';
    s3Bucket = await db.readSetting(s3BucketKey) ?? '';
    s3AccessKey = await db.readSetting(s3AccessKeyKey) ?? '';
    s3SecretKey = await db.readSetting(s3SecretKeyKey) ?? '';
    webdavUrl = await db.readSetting(webdavUrlKey) ?? '';
    webdavUser = await db.readSetting(webdavUserKey) ?? '';
    webdavPass = await db.readSetting(webdavPassKey) ?? '';
    lastOkAt = int.tryParse(await db.readSetting(lastOkAtKey) ?? '') ?? 0;
    lastError = await db.readSetting(lastErrorKey) ?? '';
    _safeNotify();
  }

  HistorySyncClient buildClient({http.Client? httpClient}) {
    switch (provider) {
      case 's3':
        return S3HistorySyncClient(
          endpoint: s3Endpoint,
          region: s3Region,
          bucket: s3Bucket,
          accessKey: s3AccessKey,
          secretKey: s3SecretKey,
          client: httpClient,
        );
      case 'webdav':
        return WebDavHistorySyncClient(
          baseUrl: webdavUrl,
          username: webdavUser,
          password: webdavPass,
          client: httpClient,
        );
      default:
        throw SyncFeedException('sync is not configured');
    }
  }

  String get _storageFingerprint => provider == 's3'
      ? 's3|$s3Endpoint|$s3Bucket|$s3AccessKey'
      : 'webdav|$webdavUrl|$webdavUser';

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
    final prevProvider = this.provider;
    final prevFingerprint = _storageFingerprint;
    if (provider.isNotEmpty) {
      final HistorySyncClient client = provider == 's3'
          ? S3HistorySyncClient(
              endpoint: endpoint,
              region: region,
              bucket: bucket,
              accessKey: accessKey.trim(),
              secretKey: secretKey.trim(),
              client: httpClient,
            )
          : WebDavHistorySyncClient(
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
    this.provider = provider;
    s3Endpoint = endpoint.trim();
    s3Region = region.trim();
    s3Bucket = bucket.trim();
    s3AccessKey = accessKey.trim();
    s3SecretKey = secretKey.trim();
    this.webdavUrl = webdavUrl.trim();
    this.webdavUser = webdavUser.trim();
    this.webdavPass = webdavPass;
    await db.writeSetting(providerKey, provider);
    await db.writeSetting(s3EndpointKey, s3Endpoint);
    await db.writeSetting(s3RegionKey, s3Region);
    await db.writeSetting(s3BucketKey, s3Bucket);
    await db.writeSetting(s3AccessKeyKey, s3AccessKey);
    await db.writeSetting(s3SecretKeyKey, s3SecretKey);
    await db.writeSetting(webdavUrlKey, this.webdavUrl);
    await db.writeSetting(webdavUserKey, this.webdavUser);
    await db.writeSetting(webdavPassKey, this.webdavPass);
    if (provider.isEmpty) {
      lastError = '';
      await db.writeSetting(lastErrorKey, '');
    } else if (provider != prevProvider ||
        _storageFingerprint != prevFingerprint) {
      await db.writeSetting(HistorySyncEngine.cursorsKey, '');
      await db.writeSetting(HistorySyncEngine.ownSegmentsKey, '');
      await db.writeSetting(HistorySyncEngine.tombsKey, '');
      await db.writeSetting(storageEpochKey, '');
      debugPrint('hit, 同步存储已切换, 游标清零重新增量拉取, provider: $provider');
    }
    debugPrint('done, 浏览记录云同步配置已保存, provider: $provider');
    _safeNotify();
  }

  Future<HistorySyncResult?> syncNow({http.Client? httpClient}) {
    if (_inFlight != null) {
      debugPrint('skip, 浏览记录云同步已在进行中');
      return _inFlight!;
    }
    if (!enabled) return Future.value(null);
    final task = _run(httpClient);
    _inFlight = task;
    return task.whenComplete(() => _inFlight = null);
  }

  Future<HistorySyncResult?> _run(http.Client? httpClient) async {
    syncing = true;
    _safeNotify();
    HistorySyncClient? client;
    try {
      client = buildClient(httpClient: httpClient);
      final engine = HistorySyncEngine(db);
      await _reuploadIfNewStorage(engine);
      final result = await engine.sync(client);
      final device = await engine.ensureDevice();
      await CredentialSync(
        db,
        onBiliSessdata: onBiliSessdata,
        onWeiboCookie: onWeiboCookie,
        onMinifluxConfig: onMinifluxConfig,
      ).sync(client, device: device);
      await AuthorVolumeSync(
        db,
        onApplied: onAuthorVolumes,
        onFeedApplied: onFeedVolumes,
      ).sync(client, device: device);
      await FilterSync(db, onApplied: onFilters).sync(client, device: device);
      await VideoProgressSync(
        db,
        onApplied: onVideoProgress,
      ).sync(client, device: device);
      lastOkAt = DateTime.now().millisecondsSinceEpoch;
      lastError = '';
      await db.writeSetting(lastOkAtKey, '$lastOkAt');
      await db.writeSetting(lastErrorKey, '');
      return result;
    } catch (e) {
      lastError = '$e';
      await db.writeSetting(lastErrorKey, lastError);
      debugPrint('fail, 浏览记录云同步失败, provider: $provider, err: $e');
      return null;
    } finally {
      if (httpClient == null) client?.close();
      syncing = false;
      _safeNotify();
    }
  }

  Future<void> _reuploadIfNewStorage(HistorySyncEngine engine) async {
    if (!enabled) return;
    final device = await engine.ensureDevice();
    final recorded = await db.readSetting(storageEpochKey);
    if (recorded == device) return;
    final count = await db.resetHistorySynced();
    await db.writeSetting(storageEpochKey, device);
    debugPrint('hit, 新存储首次同步, 本地记录全量补传一次, rows: $count');
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}