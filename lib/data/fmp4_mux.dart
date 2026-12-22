import 'dart:typed_data';

class Fmp4MuxException implements Exception {
  final String message;
  Fmp4MuxException(this.message);
  @override
  String toString() => message;
}

const _containers = {
  'moov',
  'trak',
  'mdia',
  'minf',
  'stbl',
  'mvex',
  'edts',
  'dinf',
  'tref',
  'moof',
  'traf',
};

class _Box {
  final int start;
  final String type;
  final Uint8List raw;
  List<_Box>? children;
  _Box(this.start, this.type, this.raw, this.children);
  _Box? child(String t) => children?.where((b) => b.type == t).firstOrNull;
  List<_Box> all(String t) =>
      children?.where((b) => b.type == t).toList() ?? const [];
}

List<_Box> _parseBoxes(Uint8List bytes, int from, int to) {
  final out = <_Box>[];
  var at = from;
  while (at + 8 <= to) {
    var size = _u32(bytes, at);
    final type = String.fromCharCodes(bytes.sublist(at + 4, at + 8));
    var header = 8;
    if (size == 1) {
      if (at + 16 > to) break;
      size = _u64(bytes, at + 8);
      header = 16;
    } else if (size == 0) {
      size = to - at;
    }
    if (size < header || at + size > to) {
      throw Fmp4MuxException('bad box $type at $at size $size');
    }
    final raw = Uint8List.sublistView(bytes, at, at + size);
    out.add(
      _containers.contains(type)
          ? _Box(at, type, raw, _parseBoxes(bytes, at + header, at + size))
          : _Box(at, type, raw, null),
    );
    at += size;
  }
  return out;
}

int _u32(Uint8List b, int o) => ByteData.sublistView(b, o, o + 4).getUint32(0);
int _u64(Uint8List b, int o) => ByteData.sublistView(b, o, o + 8).getUint64(0);
int _i32(Uint8List b, int o) => ByteData.sublistView(b, o, o + 4).getInt32(0);

class _Writer {
  final _b = BytesBuilder();
  void u8(int v) => _b.addByte(v);
  void u32(int v) {
    final d = ByteData(4)..setUint32(0, v);
    _b.add(d.buffer.asUint8List());
  }
  void i32(int v) {
    final d = ByteData(4)..setInt32(0, v);
    _b.add(d.buffer.asUint8List());
  }
  void u64(int v) {
    final d = ByteData(8)..setUint64(0, v);
    _b.add(d.buffer.asUint8List());
  }
  void fourcc(String s) => _b.add(s.codeUnits);
  void raw(Uint8List v) => _b.add(v);
  Uint8List take() => _b.takeBytes();
}

Uint8List _box(String type, Uint8List payload) {
  final w = _Writer()..u32(payload.length + 8)..fourcc(type)..raw(payload);
  return w.take();
}

Uint8List _fullBox(String type, int version, Uint8List payload) {
  final w = _Writer()
    ..u8(version)
    ..u8(0)
    ..u8(0)
    ..u8(0)
    ..raw(payload);
  return _box(type, w.take());
}

class _Sample {
  final int size;
  final int duration;
  final int compositionOffset;
  final bool sync;
  final int srcOffset;
  int offset = 0;
  _Sample(this.size, this.duration, this.compositionOffset, this.sync, this.srcOffset);
}

class _Trex {
  final int defaultDuration;
  final int defaultSize;
  final int defaultFlags;
  const _Trex(this.defaultDuration, this.defaultSize, this.defaultFlags);
}

class _Track {
  final Uint8List source;
  final _Box trak;
  int trackId;
  final int timescale;
  final String handler;
  final _Trex trex;
  final samples = <_Sample>[];
  final chunkLens = <int>[];
  int duration = 0;
  bool co64 = false;
  _Track(this.source, this.trak, this.trackId, this.timescale, this.handler, this.trex);
}

void _patchTime(_Box b, int timescale, int duration) {
  final v = b.raw;
  if (v[8] == 1) {
    ByteData.sublistView(v, 28, 32).setUint32(0, timescale);
    ByteData.sublistView(v, 32, 40).setUint64(0, duration);
  } else {
    ByteData.sublistView(v, 20, 24).setUint32(0, timescale);
    ByteData.sublistView(v, 24, 28).setUint32(0, duration);
  }
}

void _patchTkhd(_Box b, int duration) {
  final v = b.raw;
  if (v[8] == 1) {
    ByteData.sublistView(v, 36, 44).setUint64(0, duration);
  } else {
    ByteData.sublistView(v, 28, 32).setUint32(0, duration);
  }
}

void _patchTrackId(_Box b, int id) {
  final v = b.raw;
  if (v[8] == 1) {
    ByteData.sublistView(v, 28, 32).setUint32(0, id);
  } else {
    ByteData.sublistView(v, 20, 24).setUint32(0, id);
  }
}

_Track _readInit(Uint8List source, _Box moov, _Box trak) {
  final mdia = trak.child('mdia');
  final mdhd = mdia?.child('mdhd');
  final hdlr = mdia?.child('hdlr');
  final tkhd = trak.child('tkhd');
  if (mdhd == null || hdlr == null || tkhd == null) {
    throw Fmp4MuxException('trak missing mdhd/hdlr/tkhd');
  }
  final timescale = mdhd.raw[8] == 1 ? _u32(mdhd.raw, 28) : _u32(mdhd.raw, 20);
  final trackId = tkhd.raw[8] == 1 ? _u32(tkhd.raw, 28) : _u32(tkhd.raw, 20);
  final handler = String.fromCharCodes(hdlr.raw.sublist(16, 20));
  var trex = const _Trex(0, 0, 0);
  for (final t in moov.child('mvex')?.all('trex') ?? const <_Box>[]) {
    if (_u32(t.raw, 12) == trackId) {
      trex = _Trex(_u32(t.raw, 20), _u32(t.raw, 24), _u32(t.raw, 28));
    }
  }
  return _Track(source, trak, trackId, timescale, handler, trex);
}

void _readFragments(List<_Box> top, Map<int, _Track> tracks) {
  for (final moof in top.where((b) => b.type == 'moof')) {
    for (final traf in moof.all('traf')) {
      final tfhd = traf.child('tfhd');
      if (tfhd == null) continue;
      final flags = _u32(tfhd.raw, 8) & 0xffffff;
      var at = 12;
      final trackId = _u32(tfhd.raw, at);
      at += 4;
      final track = tracks[trackId];
      if (track == null) continue;
      var base = moof.start;
      if (flags & 0x000001 != 0) {
        base = _u64(tfhd.raw, at);
        at += 8;
      }
      if (flags & 0x000002 != 0) at += 4;
      var defDuration = track.trex.defaultDuration;
      var defSize = track.trex.defaultSize;
      var defFlags = track.trex.defaultFlags;
      if (flags & 0x000008 != 0) {
        defDuration = _u32(tfhd.raw, at);
        at += 4;
      }
      if (flags & 0x000010 != 0) {
        defSize = _u32(tfhd.raw, at);
        at += 4;
      }
      if (flags & 0x000020 != 0) {
        defFlags = _u32(tfhd.raw, at);
        at += 4;
      }
      if (flags & 0x020000 != 0) base = moof.start;
      for (final trun in traf.all('trun')) {
        final tf = _u32(trun.raw, 8) & 0xffffff;
        final version = trun.raw[8];
        final count = _u32(trun.raw, 12);
        var p = 16;
        var dataAt = base;
        if (tf & 0x000001 != 0) {
          dataAt = base + _i32(trun.raw, p);
          p += 4;
        }
        var firstFlags = defFlags;
        if (tf & 0x000004 != 0) {
          firstFlags = _u32(trun.raw, p);
          p += 4;
        }
        for (var i = 0; i < count; i++) {
          var duration = defDuration;
          var size = defSize;
          var sflags = i == 0 ? firstFlags : defFlags;
          var cto = 0;
          if (tf & 0x000100 != 0) {
            duration = _u32(trun.raw, p);
            p += 4;
          }
          if (tf & 0x000200 != 0) {
            size = _u32(trun.raw, p);
            p += 4;
          }
          if (tf & 0x000400 != 0) {
            sflags = _u32(trun.raw, p);
            p += 4;
          }
          if (tf & 0x000800 != 0) {
            cto = version == 1 ? _i32(trun.raw, p) : _u32(trun.raw, p);
            p += 4;
          }
          track.samples.add(
            _Sample(size, duration, cto, sflags & 0x00010000 == 0, dataAt),
          );
          track.duration += duration;
          dataAt += size;
        }
        track.chunkLens.add(count);
      }
    }
  }
}

Uint8List _buildStbl(_Track track, _Box oldStbl) {
  final samples = track.samples;
  final stsd = oldStbl.child('stsd');
  if (stsd == null) throw Fmp4MuxException('stsd missing');
  final runs = <List<int>>[];
  var runLen = 0;
  var runDur = -1;
  for (final s in samples) {
    if (s.duration == runDur) {
      runLen++;
    } else {
      if (runLen > 0) runs.add([runLen, runDur]);
      runDur = s.duration;
      runLen = 1;
    }
  }
  if (runLen > 0) runs.add([runLen, runDur]);
  final stts = _Writer()..u32(runs.length);
  for (final r in runs) {
    stts.u32(r[0]);
    stts.u32(r[1]);
  }
  final hasCto = samples.any((s) => s.compositionOffset != 0);
  final negCto = samples.any((s) => s.compositionOffset < 0);
  Uint8List? ctts;
  if (hasCto) {
    final c = _Writer()..u32(samples.length);
    for (final s in samples) {
      c.u32(1);
      if (negCto) {
        c.i32(s.compositionOffset);
      } else {
        c.u32(s.compositionOffset);
      }
    }
    ctts = _fullBox('ctts', negCto ? 1 : 0, c.take());
  }
  final stsc = _Writer()..u32(track.chunkLens.length);
  for (var i = 0; i < track.chunkLens.length; i++) {
    stsc.u32(i + 1);
    stsc.u32(track.chunkLens[i]);
    stsc.u32(1);
  }
  final stsz = _Writer()
    ..u32(0)
    ..u32(samples.length);
  for (final s in samples) {
    stsz.u32(s.size);
  }
  final stco = _Writer()..u32(track.chunkLens.length);
  for (var i = 0; i < track.chunkLens.length; i++) {
    if (track.co64) {
      stco.u64(0);
    } else {
      stco.u32(0);
    }
  }
  final syncs = <int>[];
  for (var i = 0; i < samples.length; i++) {
    if (samples[i].sync) syncs.add(i + 1);
  }
  Uint8List? stss;
  if (syncs.length != samples.length) {
    final s = _Writer()..u32(syncs.length);
    for (final n in syncs) {
      s.u32(n);
    }
    stss = _fullBox('stss', 0, s.take());
  }
  final w = _Writer()..raw(stsd.raw)..raw(_fullBox('stts', 0, stts.take()));
  if (ctts != null) w.raw(ctts);
  w.raw(_fullBox('stsc', 0, stsc.take()));
  w.raw(_fullBox('stsz', 0, stsz.take()));
  w.raw(_fullBox(track.co64 ? 'co64' : 'stco', 0, stco.take()));
  if (stss != null) w.raw(stss);
  return _box('stbl', w.take());
}

Uint8List _serialize(_Box b) {
  if (b.children == null) return b.raw;
  final w = _Writer();
  for (final c in b.children!) {
    w.raw(_serialize(c));
  }
  final payload = w.take();
  if (b.type == 'meta') {
    return _box('meta', Uint8List.fromList([...b.raw.sublist(8, 12), ...payload]));
  }
  return _box(b.type, payload);
}

int _findBox(Uint8List b, String type, int from, int to) {
  var at = from;
  while (at + 8 <= to) {
    final size = _u32(b, at);
    final t = String.fromCharCodes(b.sublist(at + 4, at + 8));
    if (t == type) return at;
    if (size < 8) break;
    at += size;
  }
  return -1;
}

void _fillChunkOffsets(Uint8List moov, List<_Track> tracks, int mdatStart) {
  var running = mdatStart;
  var trakAt = _findBox(moov, 'trak', 8, moov.length);
  for (final track in tracks) {
    if (trakAt < 0) break;
    final trakEnd = trakAt + _u32(moov, trakAt);
    final mdiaAt = _findBox(moov, 'mdia', trakAt + 8, trakEnd);
    final mdiaEnd = mdiaAt + _u32(moov, mdiaAt);
    final minfAt = _findBox(moov, 'minf', mdiaAt + 8, mdiaEnd);
    final minfEnd = minfAt + _u32(moov, minfAt);
    final stblAt = _findBox(moov, 'stbl', minfAt + 8, minfEnd);
    final stblEnd = stblAt + _u32(moov, stblAt);
    final coAt = _findBox(moov, track.co64 ? 'co64' : 'stco', stblAt + 8, stblEnd);
    trakAt = _findBox(moov, 'trak', trakEnd, moov.length);
    if (coAt < 0) continue;
    for (final s in track.samples) {
      s.offset = running;
      running += s.size;
    }
    var p = coAt + 16;
    var sampleAt = 0;
    for (final n in track.chunkLens) {
      final off = track.samples[sampleAt].offset;
      if (track.co64) {
        ByteData.sublistView(moov, p, p + 8).setUint64(0, off);
        p += 8;
      } else {
        ByteData.sublistView(moov, p, p + 4).setUint32(0, off);
        p += 4;
      }
      sampleAt += n;
    }
  }
}

Uint8List muxFmp4(List<Uint8List> trackFiles) {
  if (trackFiles.isEmpty) throw Fmp4MuxException('no tracks');
  final tracks = <int, _Track>{};
  final local = <int, _Track>{};
  _Box? ftyp;
  _Box? moov;
  for (final file in trackFiles) {
    final top = _parseBoxes(file, 0, file.length);
    final m = top.where((b) => b.type == 'moov').firstOrNull;
    if (m == null) throw Fmp4MuxException('moov missing');
    ftyp ??= top.where((b) => b.type == 'ftyp').firstOrNull;
    local.clear();
    for (final trak in m.all('trak')) {
      final t = _readInit(file, m, trak);
      if (local.containsKey(t.trackId)) {
        throw Fmp4MuxException('duplicate track ${t.trackId}');
      }
      local[t.trackId] = t;
      t.trackId = tracks.length + 1;
      _patchTrackId(trak.child('tkhd')!, t.trackId);
      tracks[t.trackId] = t;
    }
    _readFragments(top, local);
    moov ??= m;
  }
  int rank(String h) => h == 'vide' ? 0 : (h == 'soun' ? 1 : 2);
  final ordered = tracks.values.toList()
    ..sort((a, b) => rank(a.handler).compareTo(rank(b.handler)));
  var total = 0;
  for (final t in ordered) {
    if (t.samples.isEmpty) throw Fmp4MuxException('track ${t.trackId} empty');
    for (final s in t.samples) {
      total += s.size;
    }
  }
  final co64 = total > 0xffffffff;
  for (final t in ordered) {
    t.co64 = co64;
  }
  final mvhd = moov!.child('mvhd');
  if (mvhd == null) throw Fmp4MuxException('mvhd missing');
  final movieTimescale = mvhd.raw[8] == 1 ? _u32(mvhd.raw, 28) : _u32(mvhd.raw, 20);
  var movieDuration = 0;
  final newTraks = <_Box>[];
  final other = <_Box>[];
  for (final c in moov.children!) {
    if (c.type == 'trak' || c.type == 'mvex' || c.type == 'mvhd') continue;
    other.add(c);
  }
  for (final t in ordered) {
    final trak = t.trak;
    final mdia = trak.child('mdia')!;
    final movieDur = t.duration * movieTimescale ~/ t.timescale;
    _patchTkhd(trak.child('tkhd')!, movieDur);
    _patchTime(mdia.child('mdhd')!, t.timescale, t.duration);
    if (movieDur > movieDuration) movieDuration = movieDur;
    final minf = mdia.child('minf')!;
    final oldStbl = minf.child('stbl');
    if (oldStbl == null) throw Fmp4MuxException('stbl missing');
    final stblBytes = _buildStbl(t, oldStbl);
    final newStbl = _parseBoxes(stblBytes, 0, stblBytes.length).first;
    minf.children = [
      for (final c in minf.children!) c.type == 'stbl' ? newStbl : c,
    ];
    newTraks.add(trak);
  }
  _patchTime(mvhd, movieTimescale, movieDuration);
  moov.children = [mvhd, ...newTraks, ...other];
  final moovBytes = _serialize(moov);
  final ftypBytes = ftyp?.raw ?? _box('ftyp', _ftypPayload());
  final mdatStart = ftypBytes.length + moovBytes.length + 8;
  _fillChunkOffsets(moovBytes, ordered, mdatStart);
  final out = Uint8List(ftypBytes.length + moovBytes.length + 8 + total);
  var at = 0;
  out.setRange(at, at + ftypBytes.length, ftypBytes);
  at += ftypBytes.length;
  out.setRange(at, at + moovBytes.length, moovBytes);
  at += moovBytes.length;
  ByteData.sublistView(out, at, at + 8)
    ..setUint32(0, 8 + total)
    ..setUint32(4, 0x6d646174);
  at += 8;
  for (final t in ordered) {
    for (final s in t.samples) {
      out.setRange(at, at + s.size, t.source, s.srcOffset);
      at += s.size;
    }
  }
  return out;
}

Uint8List _ftypPayload() {
  final w = _Writer()
    ..fourcc('isom')
    ..u32(0x200)
    ..fourcc('isom')
    ..fourcc('iso2')
    ..fourcc('avc1')
    ..fourcc('mp41');
  return w.take();
}