import 'dart:convert';

const int syncFormatVersion = 1;
const String syncFileName = 'rssReader_sync.json';

class SyncFeedException implements Exception {
  final String message;
  SyncFeedException(this.message);

  @override
  String toString() => message;
}

class SyncFeedRecord {
  final String id;
  final String url;
  final String title;
  final String? customTitle;
  final String groupName;
  final int createAt;
  final int updateAt;
  final String device;

  const SyncFeedRecord({
    required this.id,
    required this.url,
    required this.title,
    required this.customTitle,
    required this.groupName,
    required this.createAt,
    required this.updateAt,
    required this.device,
  });

  SyncFeedRecord copyWith({String? url, String? device, int? updateAt}) =>
      SyncFeedRecord(
        id: id,
        url: url ?? this.url,
        title: title,
        customTitle: customTitle,
        groupName: groupName,
        createAt: createAt,
        updateAt: updateAt ?? this.updateAt,
        device: device ?? this.device,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    'title': title,
    if (customTitle != null) 'customTitle': customTitle,
    'groupName': groupName,
    'createAt': createAt,
    'updateAt': updateAt,
    'device': device,
  };

  static SyncFeedRecord? tryFromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final id = raw['id'];
    final url = raw['url'];
    if (id is! String || id.isEmpty || url is! String || url.isEmpty) {
      return null;
    }
    final custom = raw['customTitle'];
    return SyncFeedRecord(
      id: id,
      url: url,
      title: raw['title'] is String ? raw['title'] as String : '',
      customTitle: custom is String && custom.isNotEmpty ? custom : null,
      groupName: raw['groupName'] is String ? raw['groupName'] as String : '',
      createAt: _int(raw['createAt']),
      updateAt: _int(raw['updateAt']),
      device: raw['device'] is String ? raw['device'] as String : '',
    );
  }
}

class SyncReadRecord {
  final String feedUrl;
  final String guid;
  final bool isRead;
  final int updateAt;
  final String device;

  const SyncReadRecord({
    required this.feedUrl,
    required this.guid,
    required this.isRead,
    required this.updateAt,
    required this.device,
  });

  String get key => '$feedUrl\n$guid';

  SyncReadRecord copyWith({String? feedUrl, String? device}) => SyncReadRecord(
    feedUrl: feedUrl ?? this.feedUrl,
    guid: guid,
    isRead: isRead,
    updateAt: updateAt,
    device: device ?? this.device,
  );

  Map<String, dynamic> toJson() => {
    'feedUrl': feedUrl,
    'guid': guid,
    'isRead': isRead,
    'updateAt': updateAt,
    'device': device,
  };

  static SyncReadRecord? tryFromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final feedUrl = raw['feedUrl'];
    final guid = raw['guid'];
    if (feedUrl is! String ||
        feedUrl.isEmpty ||
        guid is! String ||
        guid.isEmpty) {
      return null;
    }
    return SyncReadRecord(
      feedUrl: feedUrl,
      guid: guid,
      isRead: raw['isRead'] == true,
      updateAt: _int(raw['updateAt']),
      device: raw['device'] is String ? raw['device'] as String : '',
    );
  }
}

class SyncTombRecord {
  final String url;
  final int deletedAt;
  final String device;

  const SyncTombRecord({
    required this.url,
    required this.deletedAt,
    required this.device,
  });

  SyncTombRecord copyWith({String? device}) => SyncTombRecord(
    url: url,
    deletedAt: deletedAt,
    device: device ?? this.device,
  );

  Map<String, dynamic> toJson() => {
    'url': url,
    'deletedAt': deletedAt,
    'device': device,
  };

  static SyncTombRecord? tryFromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final url = raw['url'];
    if (url is! String || url.isEmpty) return null;
    return SyncTombRecord(
      url: url,
      deletedAt: _int(raw['deletedAt']),
      device: raw['device'] is String ? raw['device'] as String : '',
    );
  }
}

class SyncSnapshot {
  final Map<String, SyncFeedRecord> feeds;
  final Map<String, SyncReadRecord> reads;
  final Map<String, SyncTombRecord> tombs;

  SyncSnapshot({
    Map<String, SyncFeedRecord>? feeds,
    Map<String, SyncReadRecord>? reads,
    Map<String, SyncTombRecord>? tombs,
  }) : feeds = feeds ?? {},
       reads = reads ?? {},
       tombs = tombs ?? {};

  String encode() => jsonEncode({
    'version': syncFormatVersion,
    'feeds': [for (final f in feeds.values) f.toJson()],
    'reads': [for (final r in reads.values) r.toJson()],
    'tombs': [for (final t in tombs.values) t.toJson()],
  });

  static SyncSnapshot decode(String raw) {
    final Object? parsed;
    try {
      parsed = jsonDecode(raw);
    } on FormatException {
      throw SyncFeedException('cloud sync data is corrupted');
    }
    if (parsed is! Map<String, dynamic> ||
        parsed['version'] != syncFormatVersion) {
      throw SyncFeedException('unsupported cloud sync data format');
    }
    final snap = SyncSnapshot();
    final feeds = parsed['feeds'];
    if (feeds is List) {
      for (final raw in feeds) {
        final f = SyncFeedRecord.tryFromJson(raw);
        if (f != null) snap.feeds[f.id] = f;
      }
    }
    final reads = parsed['reads'];
    if (reads is List) {
      for (final raw in reads) {
        final r = SyncReadRecord.tryFromJson(raw);
        if (r != null) snap.reads[r.key] = r;
      }
    }
    final tombs = parsed['tombs'];
    if (tombs is List) {
      for (final raw in tombs) {
        final t = SyncTombRecord.tryFromJson(raw);
        if (t != null) snap.tombs[t.url] = t;
      }
    }
    return snap;
  }
}

bool syncWins(
  int aUpdateAt,
  String aDevice,
  int bUpdateAt,
  String bDevice,
) {
  if (aUpdateAt != bUpdateAt) return aUpdateAt > bUpdateAt;
  return aDevice.compareTo(bDevice) > 0;
}

int _int(Object? v) => v is num ? v.toInt() : 0;
