const videoCacheCapDefaultGB = 50;
const videoCacheCapMinGB = 1;
const videoCacheCapMaxGB = 200;
const videoCacheCapBytes = videoCacheCapDefaultGB * 1024 * 1024 * 1024;
const videoPreloadDefaultLimit = 2;
const videoPreloadMinLimit = 1;
const videoPreloadMaxLimit = 5;
const videoCacheHeadTimeout = Duration(seconds: 20);
const videoCacheIdleTimeout = Duration(seconds: 30);

const videoBigDurationMs = 2 * 60 * 1000;
const videoBigBytes = 50 * 1024 * 1024;
const videoHeadSeconds = 60;
const videoReadAheadSeconds = 60;
const videoHeadFallbackBytes = 10 * 1024 * 1024;

bool videoIsBig({int? durationMs, int? sizeBytes}) =>
    (durationMs != null && durationMs >= videoBigDurationMs) ||
    (sizeBytes != null && sizeBytes >= videoBigBytes);

int videoHeadBytes({required int totalBytes, int? durationMs}) {
  if (totalBytes <= 0) return 0;
  if (durationMs == null || durationMs <= 0) {
    return totalBytes < videoHeadFallbackBytes
        ? totalBytes
        : videoHeadFallbackBytes;
  }
  final head = totalBytes * videoHeadSeconds * 1000 ~/ durationMs;
  return head.clamp(1, totalBytes);
}

int videoReadAheadBytes({required int totalBytes, int? durationMs}) {
  if (totalBytes <= 0) return 0;
  if (durationMs == null || durationMs <= 0) {
    return videoHeadFallbackBytes;
  }
  return (totalBytes * videoReadAheadSeconds * 1000 ~/ durationMs)
      .clamp(1, totalBytes);
}

const videoCacheRoleMedia = 'media';
const videoCacheRoleVideo = 'video';
const videoCacheRoleAudio = 'audio';
const videoCacheVideoToken = '{{video}}';
const videoCacheAudioToken = '{{audio}}';

String videoSourceOf(String videoKey) {
  final i = videoKey.indexOf(':');
  return i < 0 ? videoKey : videoKey.substring(0, i);
}

class VideoCacheQuality {
  final int id;
  final String label;
  const VideoCacheQuality({required this.id, required this.label});
}

class VideoCachePart {
  final String role;
  final List<String> urls;
  const VideoCachePart({required this.role, required this.urls});
}

class VideoCacheSpec {
  final String videoKey;
  final int quality;
  final List<VideoCachePart> parts;
  final Map<String, String> headers;
  final String? manifestTemplate;
  final List<VideoCacheQuality> qualities;
  final int? durationMs;
  final int? sizeBytes;
  final String trigger;
  final bool allowMetered;
  final bool relay;
  const VideoCacheSpec({
    required this.videoKey,
    required this.quality,
    required this.parts,
    this.headers = const {},
    this.manifestTemplate,
    this.qualities = const [],
    this.durationMs,
    this.sizeBytes,
    this.trigger = 'play',
    this.relay = false,
    this.allowMetered = false,
  });

  VideoCacheSpec withTrigger(String value, {bool? allowMetered}) => VideoCacheSpec(
    videoKey: videoKey,
    quality: quality,
    parts: parts,
    headers: headers,
    manifestTemplate: manifestTemplate,
    qualities: qualities,
    durationMs: durationMs,
    sizeBytes: sizeBytes,
    trigger: value,
    allowMetered: allowMetered ?? this.allowMetered,
    relay: relay,
  );

  bool get big =>
      manifestTemplate == null &&
      videoIsBig(durationMs: durationMs, sizeBytes: sizeBytes);

  bool get progressive =>
      manifestTemplate == null && parts.length == 1 && parts.first.urls.isNotEmpty;
}

class VideoCacheHit {
  final String url;
  final int quality;
  final List<VideoCacheQuality> qualities;
  const VideoCacheHit({
    required this.url,
    required this.quality,
    this.qualities = const [],
  });
}

class VideoCacheException implements Exception {
  final String message;
  VideoCacheException(this.message);
  @override
  String toString() => message;
}