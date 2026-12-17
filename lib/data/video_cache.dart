const videoCacheCapBytes = 50 * 1024 * 1024 * 1024;
const videoPreloadDefaultLimit = 2;
const videoPreloadMinLimit = 1;
const videoPreloadMaxLimit = 5;
const videoCacheHeadTimeout = Duration(seconds: 20);
const videoCacheIdleTimeout = Duration(seconds: 30);

const videoCacheRoleMedia = 'media';
const videoCacheRoleVideo = 'video';
const videoCacheRoleAudio = 'audio';
const videoCacheVideoToken = '{{video}}';
const videoCacheAudioToken = '{{audio}}';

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
  const VideoCacheSpec({
    required this.videoKey,
    required this.quality,
    required this.parts,
    this.headers = const {},
    this.manifestTemplate,
    this.qualities = const [],
  });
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