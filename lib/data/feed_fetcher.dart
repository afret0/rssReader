import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'app_db.dart';
import 'feed_parser.dart';
import 'html_plain.dart';

class FeedRefreshOutcome {
  final String feedId;
  final int newCount;
  final String? error;
  FeedRefreshOutcome(this.feedId, this.newCount, [this.error]);
}

class RefreshSummary {
  final int totalNew;
  final int failedFeeds;
  final int cleanedArticles;
  final List<FeedRefreshOutcome> outcomes;
  RefreshSummary({
    required this.totalNew,
    required this.failedFeeds,
    required this.cleanedArticles,
    required this.outcomes,
  });
}

class FeedFetcher {
  final AppDb db;
  final http.Client client;
  static const requestTimeout = Duration(seconds: 15);
  static const userAgent = 'rssReader/1.0';
  static const concurrency = 4;
  static const _uuid = Uuid();

  FeedFetcher(this.db, {http.Client? client})
      : client = client ?? http.Client();

  Future<ParsedFeed> fetchPreview(String url) async {
    final normalized = normalizeFeedUrl(url);
    final resp = await _get(normalized, {});
    if (resp.statusCode != 200) {
      throw FeedFormatException('HTTP ${resp.statusCode}');
    }
    return parseFeed(_decodeBody(resp));
  }

  static String normalizeFeedUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) throw FeedFormatException('feed URL is empty');
    if (!url.contains('://')) url = 'https://$url';
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasAuthority) {
      throw FeedFormatException('invalid feed URL');
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw FeedFormatException('only http/https URLs are supported');
    }
    return uri.toString();
  }

  Future<http.Response> _get(String url, Map<String, String> extra) {
    return client.get(Uri.parse(url), headers: {
      'User-Agent': userAgent,
      'Accept':
          'application/rss+xml, application/atom+xml, application/xml, text/xml, */*',
      ...extra,
    }).timeout(requestTimeout);
  }

  static String _decodeBody(http.Response resp) {
    final contentType = resp.headers['content-type'] ?? '';
    final charsetMatch =
        RegExp(r'charset=([\w-]+)', caseSensitive: false)
            .firstMatch(contentType);
    var encodingName = charsetMatch?.group(1);
    if (encodingName == null) {
      final head =
          latin1.decode(resp.bodyBytes.take(200).toList(), allowInvalid: true);
      final xmlMatch =
          RegExp(r'encoding="([\w-]+)"', caseSensitive: false)
              .firstMatch(head);
      encodingName = xmlMatch?.group(1);
    }
    final encoding =
        encodingName == null ? null : Encoding.getByName(encodingName);
    if (encoding != null) return encoding.decode(resp.bodyBytes);
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  static String describeError(Object e) {
    if (e is TimeoutException) return 'request timeout';
    if (e is FeedFormatException) {
      return e.message.startsWith('HTTP') || e.message.contains('URL')
          ? e.message
          : 'not a valid RSS/Atom feed';
    }
    if (e is http.ClientException) return 'network error';
    return 'fetch failed: $e';
  }

  Future<FeedRefreshOutcome> refreshFeed(Feed feed) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final headers = <String, String>{
        if (feed.etag != null && feed.etag!.isNotEmpty)
          'If-None-Match': feed.etag!,
        if (feed.lastModified != null && feed.lastModified!.isNotEmpty)
          'If-Modified-Since': feed.lastModified!,
      };
      final resp = await _get(feed.url, headers);
      if (resp.statusCode == 304) {
        await db.patchFeed(
            feed.id,
            FeedsCompanion(
              lastFetchAt: Value(now),
              lastError: const Value(null),
            ));
        return FeedRefreshOutcome(feed.id, 0);
      }
      if (resp.statusCode != 200) {
        throw FeedFormatException('HTTP ${resp.statusCode}');
      }
      final parsed = parseFeed(_decodeBody(resp));
      final existing = await db.existingGuids(feed.id);
      final entries = <ArticlesCompanion>[];
      final seen = <String>{};
      for (final item in parsed.items) {
        if (item.guid.isEmpty || existing.contains(item.guid)) continue;
        if (!seen.add(item.guid)) continue;
        entries.add(ArticlesCompanion.insert(
          id: _uuid.v4(),
          feedId: feed.id,
          guid: item.guid,
          title: item.title,
          link: Value(item.link),
          author: Value(item.author),
          contentHtml: Value(item.contentHtml),
          plain: Value(htmlToPlain(item.contentHtml)),
          plainLower:
              Value(makePlainLower(item.title, item.contentHtml)),
          publishedAt: item.publishedAtMs ?? now,
          fetchedAt: now,
        ));
      }
      await db.insertArticlesBatch(entries);
      await db.patchFeed(
          feed.id,
          FeedsCompanion(
            title: feed.customTitle == null && parsed.title.isNotEmpty
                ? Value(parsed.title)
                : const Value.absent(),
            etag: Value(resp.headers['etag']),
            lastModified: Value(resp.headers['last-modified']),
            lastFetchAt: Value(now),
            lastError: const Value(null),
          ));
      return FeedRefreshOutcome(feed.id, entries.length);
    } catch (e) {
      final message = describeError(e);
      await db.patchFeed(
          feed.id,
          FeedsCompanion(
            lastFetchAt: Value(now),
            lastError: Value(message),
          ));
      return FeedRefreshOutcome(feed.id, 0, message);
    }
  }

  Future<RefreshSummary> refreshAll() async {
    final feeds = await db.watchFeeds().first;
    final outcomes = <FeedRefreshOutcome>[];
    for (var i = 0; i < feeds.length; i += concurrency) {
      final chunk = feeds.skip(i).take(concurrency);
      outcomes.addAll(await Future.wait(chunk.map(refreshFeed)));
    }
    final cleaned =
        await db.cleanupExpired(DateTime.now().millisecondsSinceEpoch);
    return RefreshSummary(
      totalNew: outcomes.fold(0, (sum, o) => sum + o.newCount),
      failedFeeds: outcomes.where((o) => o.error != null).length,
      cleanedArticles: cleaned,
      outcomes: outcomes,
    );
  }
}