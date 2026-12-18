import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../data/image_cache_engine.dart';
import 'image_copy.dart';
import 'image_fallback.dart';
import 'rss_widgets.dart';
import 'theme.dart';

/// 按自然宽高比铺满可用空间（小图放大、大图缩小），盒 = 绘制矩形。
Widget rssFitImageToWindow(Widget child) {
  var node = child;
  if (node is Semantics) node = node.child ?? node;
  if (node is! RawImage) return child;
  final image = node.image;
  if (image == null || image.width <= 0 || image.height <= 0) return child;
  return AspectRatio(aspectRatio: image.width / image.height, child: child);
}

class RssImageRef {
  final String url;
  final String fullUrl;
  final String thumbUrl;
  final String tag;
  final double? aspect;
  RssImageRef({
    required this.url,
    String? fullUrl,
    String? thumbUrl,
    required this.tag,
    this.aspect,
  }) : fullUrl = fullUrl ?? url,
       thumbUrl = thumbUrl ?? url;
}

class RssFallbackImage extends StatefulWidget {
  final String url;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final double? width;
  final double? height;
  final Widget Function(BuildContext, Widget, int?, bool)? frameBuilder;
  final Widget Function(BuildContext, Widget, ImageChunkEvent?)? loadingBuilder;
  final Widget Function(BuildContext, Object, StackTrace?)? errorBuilder;
  final void Function(String url)? onUrlChanged;
  final void Function(Size natural)? onNatural;
  final int? cacheWidth;
  final RssImageTier tier;

  /// 原图解码前先顶这张（通常是已缓存的显示档），原图到了再换。
  final String? previewUrl;
  final bool fitToWindow;
  final double? windowAspect;
  const RssFallbackImage({
    super.key,
    required this.url,
    this.fit = BoxFit.scaleDown,
    this.alignment = Alignment.center,
    this.width,
    this.height,
    this.frameBuilder,
    this.loadingBuilder,
    this.errorBuilder,
    this.onUrlChanged,
    this.onNatural,
    this.cacheWidth,
    this.tier = RssImageTier.full,
    this.previewUrl,
    this.fitToWindow = false,
    this.windowAspect,
  });

  @override
  State<RssFallbackImage> createState() => _RssFallbackImageState();
}

class _RssFallbackImageState extends State<RssFallbackImage> {
  late String _activeUrl;
  late List<String> _fallbackL;
  int _attempt = 0;
  bool _fallbackDoneLogged = false;
  bool _gaveUpLogged = false;
  bool _settled = false;
  String? _diskPath;
  Timer? _hedgeTimer;
  ImageStream? _hedgeStream;
  ImageStreamListener? _hedgeListener;

  @override
  void initState() {
    super.initState();
    _activeUrl = resolveImageTierUrl(widget.url, widget.tier);
    _fallbackL = imageTierFallbackL(widget.url, widget.tier);
    _consultDisk();
    _armHedge();
    imageLoadModeNotifier.addListener(_onLoadModeChanged);
    imageHedgeSecondsNotifier.addListener(_onHedgeSecondsChanged);
  }

  void _consultDisk() {
    _diskPath = widget.tier == RssImageTier.thumb
        ? null
        : imageDiskCache.filePathFor(_activeUrl);
    if (_diskPath != null) imageDiskCache.touch(_activeUrl);
  }

  @override
  void dispose() {
    _cancelHedge();
    imageLoadModeNotifier.removeListener(_onLoadModeChanged);
    imageHedgeSecondsNotifier.removeListener(_onHedgeSecondsChanged);
    super.dispose();
  }

  void _armHedge() {
    if (kIsWeb || _settled || _diskPath != null) return;
    if (imageLoadModeNotifier.value != ImageLoadMode.race) return;
    final proxyUrl = widget.url;
    if (_activeUrl == proxyUrl) return;
    if (_fallbackL.indexOf(proxyUrl) < _attempt) return;
    _hedgeTimer = Timer(
      Duration(seconds: imageHedgeSecondsNotifier.value),
      _startHedge,
    );
  }

  void _cancelHedge() {
    _hedgeTimer?.cancel();
    _hedgeTimer = null;
    final stream = _hedgeStream;
    final listener = _hedgeListener;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
    _hedgeStream = null;
    _hedgeListener = null;
  }

  void _startHedge() {
    _hedgeTimer = null;
    if (!mounted || _settled) return;
    final url = widget.url;
    developer.log(
      'skip, 直连 ${imageHedgeSecondsNotifier.value}s 未出图并行拉服务器缓存, url: $_activeUrl, hedge: $url',
    );
    final network = NetworkImage(url, headers: imageRequestHeaders(url));
    final ImageProvider provider = widget.cacheWidth == null
        ? network
        : ResizeImage(network, width: widget.cacheWidth);
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, synchronous) {
        if (!mounted) return;
        if (_settled) {
          _cancelHedge();
          return;
        }
        _settled = true;
        _fallbackDoneLogged = true;
        developer.log('done, 竞速服务器缓存胜出, url: $url');
        setState(() {
          _activeUrl = url;
          _attempt = _fallbackL.indexOf(url) + 1;
        });
        _cancelHedge();
        _notifyUrl();
      },
      onError: (error, stack) {
        developer.log('fail, 竞速拉服务器缓存失败, url: $url, err: $error');
        _cancelHedge();
      },
    );
    _hedgeStream = stream;
    _hedgeListener = listener;
    stream.addListener(listener);
  }

  void _onLoadModeChanged() {
    final resolved = resolveImageTierUrl(widget.url, widget.tier);
    if (resolved == _activeUrl) {
      _cancelHedge();
      _fallbackL = imageTierFallbackL(widget.url, widget.tier);
      _consultDisk();
      _armHedge();
      return;
    }
    _cancelHedge();
    setState(() {
      _activeUrl = resolved;
      _fallbackL = imageTierFallbackL(widget.url, widget.tier);
      _attempt = 0;
      _fallbackDoneLogged = false;
      _gaveUpLogged = false;
      _settled = false;
      _consultDisk();
    });
    _armHedge();
    _notifyUrl();
  }

  void _onHedgeSecondsChanged() {
    if (_hedgeTimer == null) return;
    _cancelHedge();
    _armHedge();
  }

  @override
  void didUpdateWidget(RssFallbackImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.tier != widget.tier) {
      _cancelHedge();
      _activeUrl = resolveImageTierUrl(widget.url, widget.tier);
      _fallbackL = imageTierFallbackL(widget.url, widget.tier);
      _attempt = 0;
      _fallbackDoneLogged = false;
      _gaveUpLogged = false;
      _settled = false;
      _consultDisk();
      _armHedge();
      _notifyUrl();
    }
  }

  void _notifyUrl() {
    final cb = widget.onUrlChanged;
    if (cb == null) return;
    final url = _activeUrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) cb(url);
    });
  }

  void _reportNatural(Widget child) {
    final cb = widget.onNatural;
    if (cb == null) return;
    var node = child;
    if (node is Semantics) node = node.child ?? node;
    if (node is! RawImage) return;
    final image = node.image;
    if (image == null) return;
    final scale = node.scale == 0 ? 1.0 : node.scale;
    final size = Size(image.width / scale, image.height / scale);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) cb(size);
    });
  }

  void _onImageError(Object error) {
    final failedUrl = _activeUrl;
    final failedDisk = _diskPath;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _activeUrl != failedUrl) return;
      _cancelHedge();
      if (failedDisk != null && _diskPath == failedDisk) {
        developer.log(
          'hit, 磁盘缓存图片解码失败回退网络, url: $_activeUrl, err: $error',
        );
        unawaited(imageDiskCache.evict(_activeUrl));
        setState(() {
          _diskPath = null;
          _settled = false;
        });
        _armHedge();
        return;
      }
      if (_attempt >= _fallbackL.length) {
        if (!_gaveUpLogged) {
          _gaveUpLogged = true;
          developer.log(
            'fail, 图片加载失败且兜底已用尽, url: $_activeUrl, attempt: ${_attempt + 1}, err: $error',
          );
        }
        return;
      }
      final next = _fallbackL[_attempt];
      developer.log(
        'hit, 图片加载失败换兜底重试, attempt: ${_attempt + 1}, $_activeUrl -> $next, err: $error',
      );
      setState(() {
        _activeUrl = next;
        _attempt++;
        _settled = false;
        _consultDisk();
      });
      _armHedge();
      _notifyUrl();
    });
  }

  @override
  Widget build(BuildContext context) {
    final diskPath = _diskPath;
    Widget fitWindow(Widget child, int? frame) {
      if (!widget.fitToWindow) return child;
      if (frame != null) return rssFitImageToWindow(child);
      final a = widget.windowAspect;
      if (a != null && a > 0) return AspectRatio(aspectRatio: a, child: child);
      return child;
    }

    Widget frameBuilder(
      BuildContext context,
      Widget child,
      int? frame,
      bool syncLoaded,
    ) {
      final firstFrame = frame != null && !_settled;
      if (frame != null) {
        if (!_settled) {
          _settled = true;
          _cancelHedge();
        }
        if (_attempt > 0 && !_fallbackDoneLogged) {
          _fallbackDoneLogged = true;
          developer.log(
            'done, 图片兜底加载成功, url: $_activeUrl, attempt: ${_attempt + 1}',
          );
        }
        if (firstFrame &&
            diskPath == null &&
            widget.tier != RssImageTier.thumb) {
          imageDiskCache.enqueue(
            _activeUrl,
            headers: imageRequestHeaders(_activeUrl),
            trigger: 'view',
          );
        }
        _reportNatural(child);
      }
      if (frame == null &&
          widget.previewUrl != null &&
          resolveImageTierUrl(widget.previewUrl!, RssImageTier.display) !=
              _activeUrl) {
        return fitWindow(
          RssFallbackImage(
            url: widget.previewUrl!,
            tier: RssImageTier.display,
            fit: BoxFit.contain,
            fitToWindow: widget.fitToWindow,
          ),
          frame,
        );
      }
      final built =
          widget.frameBuilder?.call(context, child, frame, syncLoaded) ?? child;
      return fitWindow(built, frame);
    }

    Widget errorBuilder(BuildContext context, Object error, StackTrace? stack) {
      _onImageError(error);
      return widget.errorBuilder?.call(context, error, stack) ??
          const SizedBox.shrink();
    }

    if (diskPath != null) {
      return Image.file(
        File(diskPath),
        cacheWidth: widget.cacheWidth,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        alignment: widget.alignment,
        frameBuilder: frameBuilder,
        errorBuilder: errorBuilder,
      );
    }
    return Image.network(
      _activeUrl,
      headers: imageRequestHeaders(_activeUrl),
      cacheWidth: widget.cacheWidth,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      alignment: widget.alignment,
      frameBuilder: frameBuilder,
      loadingBuilder: widget.loadingBuilder,
      errorBuilder: errorBuilder,
    );
  }
}

class RssImageThumbStrip extends StatefulWidget {
  final List<RssImageRef> images;
  final int activeIndex;
  final void Function(int index) onTap;
  const RssImageThumbStrip({
    super.key,
    required this.images,
    required this.activeIndex,
    required this.onTap,
  });

  @override
  State<RssImageThumbStrip> createState() => _RssImageThumbStripState();
}

class _RssImageThumbStripState extends State<RssImageThumbStrip> {
  static const double _thumb = 56;
  static const double _step = _thumb + RssSpacing.sm;
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _follow(false));
  }

  @override
  void didUpdateWidget(RssImageThumbStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeIndex != widget.activeIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _follow(true));
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _follow(bool animate) {
    if (!mounted || !_scroll.hasClients) return;
    final pos = _scroll.position;
    final center = widget.activeIndex * _step + _thumb / 2;
    final target = (center - pos.viewportDimension / 2).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (target == pos.pixels) return;
    if (animate) {
      _scroll.animateTo(
        target,
        duration: RssMotion.base,
        curve: RssMotion.curve,
      );
    } else {
      _scroll.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    return SizedBox(
      height: _thumb,
      child: ListView.separated(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        itemCount: widget.images.length,
        separatorBuilder: (_, _) => const SizedBox(width: RssSpacing.sm),
        itemBuilder: (context, i) {
          final active = i == widget.activeIndex;
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.onTap(i),
              child: Container(
                width: _thumb,
                height: _thumb,
                decoration: BoxDecoration(
                  borderRadius: RssRadius.field,
                  border: Border.all(
                    color: active ? t.accent : t.hairline,
                    width: active ? 2 : 1,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(RssRadius.sm - 2),
                  child: RssFallbackImage(
                    url: widget.images[i].thumbUrl,
                    tier: RssImageTier.thumb,
                    width: _thumb,
                    height: _thumb,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

typedef RssGallerySave = Future<String> Function(
  String name,
  String mime,
  Uint8List bytes,
);

@visibleForTesting
RssGallerySave? rssGallerySaveOverride;

@visibleForTesting
Future<void> Function(Uint8List bytes)? rssClipboardImageOverride;

Future<String> _channelGallerySave(
  String name,
  String mime,
  Uint8List bytes,
) async {
  const channel = MethodChannel('rss_reader/update');
  final outcome = await channel.invokeMethod<String>('saveImageToGallery', {
    'name': name,
    'mime': mime,
    'bytes': bytes,
  });
  return outcome ?? 'ok';
}

const _galleryMimeByExt = {
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.png': 'image/png',
  '.gif': 'image/gif',
  '.webp': 'image/webp',
  '.bmp': 'image/bmp',
  '.heic': 'image/heic',
  '.heif': 'image/heif',
};

String _galleryFileName(String url, String? contentType) {
  final name = Uri.tryParse(url)?.pathSegments.lastOrNull ?? '';
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot).toLowerCase();
  if (_galleryMimeByExt.containsKey(ext)) return name;
  final mime = (contentType ?? '').split(';').first.trim().toLowerCase();
  final suffix =
      _galleryMimeByExt.entries
          .where((e) => e.value == mime)
          .map((e) => e.key)
          .firstOrNull ??
      '.jpg';
  return (name.isEmpty ? 'image' : name) + suffix;
}

Future<void> showImageMenu(
  BuildContext context,
  Offset pos,
  String url, {
  required void Function(String url) onOpen,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final action = await showRowMenu<String>(context, pos, [
    if (isAndroid) rowMenuItem('album', '保存到相册'),
    rowMenuItem('copyImage', '复制图片'),
    if (!kIsWeb) rowMenuItem('save', '图片另存为'),
    rowMenuItem('copy', '复制图片链接'),
    rowMenuItem('open', '打开图片'),
  ]);
  if (!context.mounted) return;
  switch (action) {
    case 'open':
      onOpen(url);
    case 'copy':
      await copyText(context, url);
    case 'copyImage':
      try {
        final resp = await http.get(
          Uri.parse(url),
          headers: imageRequestHeaders(url),
        );
        if (resp.statusCode != 200) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        await (rssClipboardImageOverride ?? writeClipboardImage)(resp.bodyBytes);
        messenger.showSnackBar(const SnackBar(content: Text('图片已复制')));
      } catch (e) {
        developer.log('fail, 复制图片失败, url: $url, err: $e');
        final msg = e is PlatformException ? (e.message ?? e.code) : '$e';
        messenger.showSnackBar(SnackBar(content: Text('复制失败: $msg')));
      }
    case 'album':
      try {
        final resp = await http.get(
          Uri.parse(url),
          headers: imageRequestHeaders(url),
        );
        if (resp.statusCode != 200) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        final name = _galleryFileName(url, resp.headers['content-type']);
        final mime =
            _galleryMimeByExt[name
                .substring(name.lastIndexOf('.'))
                .toLowerCase()]!;
        final save = rssGallerySaveOverride ?? _channelGallerySave;
        final outcome = await save(name, mime, resp.bodyBytes);
        if (outcome == 'unsupported') {
          developer.log('skip, Android 10 以下不支持保存到相册, url: $url');
          messenger.showSnackBar(
            const SnackBar(content: Text('保存失败: Android 10 以下不支持保存到相册')),
          );
        } else {
          messenger.showSnackBar(const SnackBar(content: Text('已保存到相册')));
        }
      } catch (e) {
        developer.log('fail, 保存到相册失败, url: $url, err: $e');
        final msg = e is PlatformException ? (e.message ?? e.code) : '$e';
        messenger.showSnackBar(SnackBar(content: Text('保存失败: $msg')));
      }
    case 'save':
      final segment = Uri.tryParse(url)?.pathSegments.lastOrNull ?? '';
      final name = segment.isEmpty ? 'image' : segment;
      final panelFirst =
          !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.macOS ||
              defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux);
      if (panelFirst) {
        await _saveImagePanelFirst(messenger, url, name);
      } else {
        await _saveImageBytesFirst(messenger, url, name);
      }
  }
}

Future<void> _saveImagePanelFirst(
  ScaffoldMessengerState messenger,
  String url,
  String name,
) async {
  final download = http.get(Uri.parse(url), headers: imageRequestHeaders(url));
  Uri? target;
  try {
    target = await FilePicker.saveFile(
      dialogTitle: '保存图片',
      fileName: name,
      bytes: Uint8List(0),
    );
  } catch (e) {
    unawaited(download.then((_) {}, onError: (_) {}));
    developer.log('fail, 另存为保存面板打开失败, url: $url, err: $e');
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
    return;
  }
  if (target == null) {
    unawaited(download.then((_) {}, onError: (_) {}));
    developer.log('skip, 另存为已取消, 在途下载作废, url: $url');
    return;
  }
  final path = target.toFilePath();
  try {
    final resp = await download;
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    await File(path).writeAsBytes(resp.bodyBytes);
    messenger.showSnackBar(const SnackBar(content: Text('已保存')));
  } catch (e) {
    developer.log('fail, 图片另存为失败, url: $url, path: $path, err: $e');
    _deleteEmptyPlaceholder(path);
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
  }
}

Future<void> _saveImageBytesFirst(
  ScaffoldMessengerState messenger,
  String url,
  String name,
) async {
  try {
    final resp = await http.get(
      Uri.parse(url),
      headers: imageRequestHeaders(url),
    );
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    final target = await FilePicker.saveFile(
      dialogTitle: '保存图片',
      fileName: name,
      bytes: resp.bodyBytes,
    );
    if (target != null) {
      messenger.showSnackBar(const SnackBar(content: Text('已保存')));
    }
  } catch (e) {
    developer.log('fail, 图片另存为失败, url: $url, err: $e');
    messenger.showSnackBar(SnackBar(content: Text('保存失败: $e')));
  }
}

void _deleteEmptyPlaceholder(String path) {
  try {
    final file = File(path);
    if (file.existsSync() && file.lengthSync() == 0) file.deleteSync();
  } catch (e) {
    developer.log('skip, 另存为空占位文件清理失败, path: $path, err: $e');
  }
}

Widget imageErrorBadge(BuildContext context) {
  final t = inkOf(context);
  return Container(
    padding: const EdgeInsets.all(RssSpacing.md),
    decoration: BoxDecoration(
      color: t.surfaceAlt,
      borderRadius: RssRadius.field,
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.broken_image_outlined, size: 16, color: t.inkFaint),
        const SizedBox(width: RssSpacing.sm),
        Text('图片加载失败', style: TextStyle(fontSize: 12, color: t.inkFaint)),
      ],
    ),
  );
}
