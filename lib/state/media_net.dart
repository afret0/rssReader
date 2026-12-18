enum MediaNet { off, wifi, all }

extension MediaNetX on MediaNet {
  String get id => switch (this) {
    MediaNet.off => 'off',
    MediaNet.wifi => 'wifi',
    MediaNet.all => 'all',
  };

  String get label => switch (this) {
    MediaNet.off => '关闭',
    MediaNet.wifi => '仅 Wi-Fi',
    MediaNet.all => 'Wi-Fi 和流量',
  };

  bool get enabled => this != MediaNet.off;

  bool get cellular => this == MediaNet.all;

  static MediaNet parse(String? value) => switch (value) {
    'off' => MediaNet.off,
    'all' => MediaNet.all,
    _ => MediaNet.wifi,
  };
}
