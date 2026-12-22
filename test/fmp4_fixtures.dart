import 'dart:typed_data';

const _testContainers = {
  'moov',
  'trak',
  'mdia',
  'minf',
  'stbl',
  'mvex',
  'moof',
  'traf',
};

class TBox {
  final String type;
  final int start;
  final Uint8List raw;
  final List<TBox> children;
  TBox(this.type, this.start, this.raw, this.children);
  TBox? child(String t) => children.where((b) => b.type == t).firstOrNull;
  List<TBox> all(String t) => children.where((b) => b.type == t).toList();
}

List<TBox> parseTBoxes(Uint8List b, [int from = 0, int? to]) {
  final end = to ?? b.length;
  final out = <TBox>[];
  var at = from;
  while (at + 8 <= end) {
    final size = ByteData.sublistView(b, at, at + 4).getUint32(0);
    final type = String.fromCharCodes(b.sublist(at + 4, at + 8));
    if (size < 8 || at + size > end) break;
    final raw = Uint8List.sublistView(b, at, at + size);
    out.add(
      _testContainers.contains(type)
          ? TBox(type, at, raw, parseTBoxes(b, at + 8, at + size))
          : TBox(type, at, raw, const []),
    );
    at += size;
  }
  return out;
}

int tU32(Uint8List b, int o) => ByteData.sublistView(b, o, o + 4).getUint32(0);
int tI32(Uint8List b, int o) => ByteData.sublistView(b, o, o + 4).getInt32(0);

class _W {
  final b = BytesBuilder();
  void u8(int v) => b.addByte(v);
  void u16(int v) {
    final d = ByteData(2)..setUint16(0, v);
    b.add(d.buffer.asUint8List());
  }
  void u32(int v) {
    final d = ByteData(4)..setUint32(0, v);
    b.add(d.buffer.asUint8List());
  }
  void i32(int v) {
    final d = ByteData(4)..setInt32(0, v);
    b.add(d.buffer.asUint8List());
  }
  void fcc(String s) => b.add(s.codeUnits);
  void raw(List<int> v) => b.add(v);
  Uint8List take() => b.takeBytes();
}

Uint8List tBox(String type, List<int> payload) {
  final w = _W()
    ..u32(payload.length + 8)
    ..fcc(type)
    ..raw(payload);
  return w.take();
}

Uint8List tFullBox(String type, int version, int flags, List<int> payload) {
  final w = _W()
    ..u8(version)
    ..u8((flags >> 16) & 0xff)
    ..u8((flags >> 8) & 0xff)
    ..u8(flags & 0xff)
    ..raw(payload);
  return tBox(type, w.take());
}

class Fmp4Fixture {
  final Uint8List file;
  final List<Uint8List> samples;
  Fmp4Fixture(this.file, this.samples);
}

Fmp4Fixture buildFmp4Track({
  String handler = 'vide',
  int timescale = 1000,
  int trackId = 1,
  required List<int> sizes,
  List<int>? durations,
  List<int>? compositionOffsets,
  List<int>? sampleFlags,
  int defaultDuration = 0,
  int defaultSize = 0,
  int defaultFlags = 0x02000000,
  List<int>? chunkSplit,
  bool useTrexDefaults = false,
}) {
  final samples = <Uint8List>[
    for (var i = 0; i < sizes.length; i++)
      Uint8List.fromList(List.filled(sizes[i], (i * 13 + 5) & 0xff)),
  ];
  final durs = durations ?? List.filled(sizes.length, defaultDuration);
  final mvhdPayload = _W()
    ..u32(0)
    ..u32(0)
    ..u32(1000)
    ..u32(0)
    ..u32(0x00010000)
    ..u16(0x0100)
    ..u16(0)
    ..u32(0)
    ..u32(0)
    ..raw(List.filled(36, 0))
    ..raw(List.filled(24, 0))
    ..u32(trackId + 1);
  final tkhdPayload = _W()
    ..u32(0)
    ..u32(0)
    ..u32(trackId)
    ..u32(0)
    ..u32(0)
    ..raw(List.filled(8, 0))
    ..u16(0)
    ..u16(0)
    ..u16(handler == 'soun' ? 0x0100 : 0)
    ..u16(0)
    ..raw(List.filled(36, 0))
    ..u32(0)
    ..u32(0);
  final mdhdPayload = _W()
    ..u32(0)
    ..u32(0)
    ..u32(timescale)
    ..u32(0)
    ..u16(0x55c4)
    ..u16(0);
  final hdlrPayload = _W()
    ..u32(0)
    ..fcc(handler)
    ..raw(List.filled(12, 0))
    ..u8(0);
  final stsd = tFullBox('stsd', 0, 0, (_W()..u32(0)).take());
  final stbl = tBox('stbl', stsd);
  final minf = tBox('minf', stbl);
  final mdia = tBox(
    'mdia',
    Uint8List.fromList([
      ...tFullBox('mdhd', 0, 0, mdhdPayload.take()),
      ...tFullBox('hdlr', 0, 0, hdlrPayload.take()),
      ...minf,
    ]),
  );
  final trak = tBox(
    'trak',
    Uint8List.fromList([
      ...tFullBox('tkhd', 0, 3, tkhdPayload.take()),
      ...mdia,
    ]),
  );
  final trexPayload = _W()
    ..u32(trackId)
    ..u32(1)
    ..u32(defaultDuration)
    ..u32(useTrexDefaults && sizes.isNotEmpty ? sizes.first : defaultSize)
    ..u32(defaultFlags);
  final mvex = tBox('mvex', tFullBox('trex', 0, 0, trexPayload.take()));
  final moov = tBox(
    'moov',
    Uint8List.fromList([
      ...tFullBox('mvhd', 0, 0, mvhdPayload.take()),
      ...trak,
      ...mvex,
    ]),
  );
  final ftyp = tBox(
    'ftyp',
    (_W()
          ..fcc('isom')
          ..u32(0x200)
          ..fcc('isom')
          ..fcc('iso2')
          ..fcc('avc1')
          ..fcc('mp41'))
        .take(),
  );
  final boundaries = <int>[0];
  if (chunkSplit != null) {
    boundaries.addAll(chunkSplit);
  } else {
    boundaries.add(sizes.length);
  }
  Uint8List buildMoof(int dataOffsetBase) {
    final truns = <Uint8List>[];
    var running = dataOffsetBase;
    for (var c = 0; c + 1 < boundaries.length; c++) {
      final from = boundaries[c];
      final to = boundaries[c + 1];
      var flags = 0x000001;
      if (!useTrexDefaults) flags |= 0x000100 | 0x000200;
      if (!useTrexDefaults && sampleFlags != null) flags |= 0x000400;
      if (compositionOffsets != null) flags |= 0x000800;
      final version = compositionOffsets != null &&
              compositionOffsets.any((v) => v < 0)
          ? 1
          : 0;
      final w = _W()
        ..u32(to - from)
        ..i32(running);
      for (var i = from; i < to; i++) {
        if (!useTrexDefaults) {
          w.u32(durs[i]);
          w.u32(sizes[i]);
        }
        if (!useTrexDefaults && sampleFlags != null) w.u32(sampleFlags[i]);
        if (compositionOffsets != null) {
          if (version == 1) {
            w.i32(compositionOffsets[i]);
          } else {
            w.u32(compositionOffsets[i]);
          }
        }
        running += sizes[i];
      }
      truns.add(tFullBox('trun', version, flags, w.take()));
    }
    final tfhd = tFullBox(
      'tfhd',
      0,
      0x020000,
      (_W()..u32(trackId)).take(),
    );
    final traf = tBox(
      'traf',
      Uint8List.fromList([
        ...tfhd,
        for (final t in truns) ...t,
      ]),
    );
    final mfhd = tFullBox('mfhd', 0, 0, (_W()..u32(1)).take());
    return tBox(
      'moof',
      Uint8List.fromList([...mfhd, ...traf]),
    );
  }

  final probe = buildMoof(0);
  final moof = buildMoof(probe.length + 8);
  final mdatPayload = Uint8List.fromList([
    for (final s in samples) ...s,
  ]);
  final mdat = tBox('mdat', mdatPayload);
  return Fmp4Fixture(
    Uint8List.fromList([...ftyp, ...moov, ...moof, ...mdat]),
    samples,
  );
}