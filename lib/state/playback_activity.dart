typedef PlaybackActivityProbe = bool Function();

PlaybackActivityProbe? playbackActivityOverride;

bool Function() _defaultProbe = () => false;

void setDefaultPlaybackActivityProbe(bool Function() probe) {
  _defaultProbe = probe;
}

bool get playbackActive => (playbackActivityOverride ?? _defaultProbe)();
