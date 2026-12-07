import 'dart:async';
import 'dart:io';
import 'dart:math';

const _relayUa =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const _relayReferer = 'https://www.bilibili.com';

class _RelayEntry {
  _RelayEntry(this.urls) : createdAt = DateTime.now();
  final List<String> urls;
  final DateTime createdAt;
}

class BiliRelay {
  static const entryTtl = Duration(hours: 2);
  static const maxEntries = 64;
  static const upstreamTimeout = Duration(seconds: 15);

  HttpServer? _server;
  Future<int>? _starting;
  HttpClient? _client;
  final String _token = _newToken();
  final Map<String, _RelayEntry> _entries = {};
  int _seq = 0;

  static String _newToken() {
    final rnd = Random.secure();
    return List.generate(
      16,
      (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<int> ensureStarted() {
    final server = _server;
    if (server != null) return Future.value(server.port);
    return _starting ??= () async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen(_handle, onError: (Object _) {});
      _server = s;
      return s.port;
    }();
  }

  String register(List<String> urls) {
    final server = _server;
    if (server == null) throw StateError('bili relay not started');
    if (urls.isEmpty) throw ArgumentError('empty relay urls');
    _evict();
    final id = '${_seq++}';
    _entries[id] = _RelayEntry(List.unmodifiable(urls));
    return 'http://127.0.0.1:${server.port}/bili/$_token/$id';
  }

  List<String>? debugRegistered(String relayUrl) {
    final seg = Uri.parse(relayUrl).pathSegments;
    if (seg.length != 3) return null;
    return _entries[seg[2]]?.urls;
  }

  void _evict() {
    final now = DateTime.now();
    _entries.removeWhere((_, e) => now.difference(e.createdAt) > entryTtl);
    while (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    _starting = null;
    _entries.clear();
    _client?.close(force: true);
    _client = null;
    await server?.close(force: true);
  }

  HttpClient get _upstream => _client ??= HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = const Duration(seconds: 10);

  Future<void> _handle(HttpRequest req) async {
    final out = req.response;
    try {
      final seg = req.uri.pathSegments;
      final entry = seg.length == 3 && seg[0] == 'bili' && seg[1] == _token
          ? _entries[seg[2]]
          : null;
      if (entry == null ||
          DateTime.now().difference(entry.createdAt) > entryTtl) {
        out.statusCode = HttpStatus.gone;
        await out.close();
        return;
      }
      final range = req.headers.value(HttpHeaders.rangeHeader);
      HttpClientResponse? up;
      for (var i = 0; i < entry.urls.length; i++) {
        try {
          final r = await _upstream.getUrl(Uri.parse(entry.urls[i]));
          r.headers.set(HttpHeaders.userAgentHeader, _relayUa);
          r.headers.set(HttpHeaders.refererHeader, _relayReferer);
          if (range != null) r.headers.set(HttpHeaders.rangeHeader, range);
          final resp = await r.close().timeout(upstreamTimeout);
          final retryable =
              resp.statusCode == HttpStatus.forbidden ||
              resp.statusCode == HttpStatus.notFound ||
              resp.statusCode >= 500;
          if (retryable && i < entry.urls.length - 1) {
            await resp.drain<void>();
            continue;
          }
          up = resp;
          break;
        } catch (_) {
          if (i == entry.urls.length - 1) rethrow;
        }
      }
      if (up == null) {
        out.statusCode = HttpStatus.badGateway;
        await out.close();
        return;
      }
      out.statusCode = up.statusCode;
      out.bufferOutput = false;
      for (final h in const [
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.contentTypeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final v = up.headers.value(h);
        if (v != null) out.headers.set(h, v);
      }
      await up.pipe(out);
    } catch (_) {
      try {
        out.statusCode = HttpStatus.badGateway;
      } catch (_) {}
      try {
        await out.close();
      } catch (_) {}
    }
  }
}

final biliRelay = BiliRelay();
