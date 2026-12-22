import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rss_reader/data/fmp4_mux.dart';

import 'fmp4_fixtures.dart';

TBox _trakOf(Uint8List out, String handler) {
  final moov = parseTBoxes(out).where((b) => b.type == 'moov').single;
  return moov.all('trak').firstWhere(
    (t) =>
        String.fromCharCodes(
          t.child('mdia')!.child('hdlr')!.raw.sublist(16, 20),
        ) ==
        handler,
  );
}

TBox _stblChild(TBox trak, String type) =>
    trak.child('mdia')!.child('minf')!.child('stbl')!.child(type)!;

List<int> _stcoOffsets(TBox trak) {
  final stbl = trak.child('mdia')!.child('minf')!.child('stbl')!;
  final co = stbl.child('stco') ?? stbl.child('co64')!;
  final wide = co.type == 'co64';
  final n = tU32(co.raw, 12);
  return [
    for (var i = 0; i < n; i++)
      wide
          ? ByteData.sublistView(co.raw, 16 + i * 8, 24 + i * 8).getUint64(0)
          : tU32(co.raw, 16 + i * 4),
  ];
}

void main() {
  test('mux merges video and audio into one progressive file', () {
    final v = buildFmp4Track(
      handler: 'vide',
      timescale: 1000,
      sizes: [3, 4, 5, 6],
      durations: [100, 100, 100, 100],
      compositionOffsets: [0, 50, -20, 30],
      sampleFlags: [0x02000000, 0x00010000, 0x00010000, 0x00010000],
    );
    final a = buildFmp4Track(
      handler: 'soun',
      timescale: 44100,
      sizes: [2, 2, 2],
      defaultDuration: 1024,
      useTrexDefaults: true,
    );
    final out = muxFmp4([a.file, v.file]);
    final top = parseTBoxes(out);
    expect(top.map((b) => b.type), ['ftyp', 'moov', 'mdat']);
    final moov = top[1];
    expect(moov.child('mvex'), isNull);
    expect(moov.all('trak'), hasLength(2));
    final mvhd = moov.child('mvhd')!;
    expect(tU32(mvhd.raw, 20), 1000);
    expect(tU32(mvhd.raw, 24), 400);
    final vt = _trakOf(out, 'vide');
    final at = _trakOf(out, 'soun');
    expect(tU32(vt.child('tkhd')!.raw, 20), 2);
    expect(tU32(at.child('tkhd')!.raw, 20), 1);
    expect(tU32(vt.child('mdia')!.child('mdhd')!.raw, 24), 400);
    expect(tU32(at.child('mdia')!.child('mdhd')!.raw, 24), 3072);
    final vstsz = _stblChild(vt, 'stsz');
    expect(tU32(vstsz.raw, 16), 4);
    expect([for (var i = 0; i < 4; i++) tU32(vstsz.raw, 20 + i * 4)], [
      3,
      4,
      5,
      6,
    ]);
    final vstts = _stblChild(vt, 'stts');
    expect(tU32(vstts.raw, 12), 1);
    expect(tU32(vstts.raw, 16), 4);
    expect(tU32(vstts.raw, 20), 100);
    final ctts = _stblChild(vt, 'ctts');
    expect(ctts.raw[8], 1);
    expect([for (var i = 0; i < 4; i++) tI32(ctts.raw, 20 + i * 8)], [
      0,
      50,
      -20,
      30,
    ]);
    final stss = _stblChild(vt, 'stss');
    expect(tU32(stss.raw, 12), 1);
    expect(tU32(stss.raw, 16), 1);
    expect(at.child('mdia')!.child('minf')!.child('stbl')!.child('stss'), isNull);
    final astts = _stblChild(at, 'stts');
    expect(tU32(astts.raw, 16), 3);
    expect(tU32(astts.raw, 20), 1024);
    final mdat = top[2];
    final dataStart = mdat.start + 8;
    expect(_stcoOffsets(vt), [dataStart]);
    expect(_stcoOffsets(at), [dataStart + 18]);
    var at2 = dataStart;
    for (final s in v.samples) {
      expect(out.sublist(at2, at2 + s.length), s);
      at2 += s.length;
    }
    for (final s in a.samples) {
      expect(out.sublist(at2, at2 + s.length), s);
      at2 += s.length;
    }
    expect(at2, out.length);
  });

  test('multiple truns become sequential chunks', () {
    final v = buildFmp4Track(
      sizes: [3, 4, 5, 6],
      durations: [100, 100, 200, 200],
      chunkSplit: [2, 4],
    );
    final out = muxFmp4([v.file]);
    final vt = _trakOf(out, 'vide');
    final stsc = _stblChild(vt, 'stsc');
    expect(tU32(stsc.raw, 12), 2);
    expect(tU32(stsc.raw, 16), 1);
    expect(tU32(stsc.raw, 20), 2);
    expect(tU32(stsc.raw, 28), 2);
    expect(tU32(stsc.raw, 32), 2);
    final stts = _stblChild(vt, 'stts');
    expect(tU32(stts.raw, 12), 2);
    final mdat = parseTBoxes(out).firstWhere((b) => b.type == 'mdat');
    expect(_stcoOffsets(vt), [mdat.start + 8, mdat.start + 8 + 7]);
  });

  test('non-negative composition offsets use ctts version 0', () {
    final v = buildFmp4Track(
      sizes: [3, 4],
      durations: [100, 100],
      compositionOffsets: [0, 40],
    );
    final out = muxFmp4([v.file]);
    final ctts = _stblChild(_trakOf(out, 'vide'), 'ctts');
    expect(ctts.raw[8], 0);
    expect(tU32(ctts.raw, 28), 40);
  });

  test('single track file passes through the muxer', () {
    final a = buildFmp4Track(
      handler: 'soun',
      timescale: 44100,
      sizes: [2, 2],
      defaultDuration: 1024,
      useTrexDefaults: true,
    );
    final out = muxFmp4([a.file]);
    final moov = parseTBoxes(out).firstWhere((b) => b.type == 'moov');
    expect(moov.all('trak'), hasLength(1));
    expect(tU32(moov.child('mvhd')!.raw, 24), 2048 * 1000 ~/ 44100);
  });

  test('invalid inputs throw', () {
    expect(() => muxFmp4([]), throwsA(isA<Fmp4MuxException>()));
    expect(
      () => muxFmp4([tBox('ftyp', List.filled(8, 0))]),
      throwsA(isA<Fmp4MuxException>()),
    );
    final empty = buildFmp4Track(sizes: [], durations: []);
    expect(() => muxFmp4([empty.file]), throwsA(isA<Fmp4MuxException>()));
  });
}