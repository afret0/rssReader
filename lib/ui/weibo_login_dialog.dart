import 'dart:async';

import 'package:flutter/material.dart';

import '../data/weibo_login.dart';
import '../state/app_store.dart';
import 'theme.dart';

Future<bool> showWeiboLoginDialog(BuildContext context, AppStore store) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => Dialog(child: _WeiboLoginBody(store: store)),
  );
  return ok == true;
}

class _WeiboLoginBody extends StatefulWidget {
  final AppStore store;
  const _WeiboLoginBody({required this.store});

  @override
  State<_WeiboLoginBody> createState() => _WeiboLoginBodyState();
}

class _WeiboLoginBodyState extends State<_WeiboLoginBody> {
  WeiboQr? _qr;
  String _status = 'loading';
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    _poll?.cancel();
    setState(() {
      _status = 'loading';
      _qr = null;
    });
    try {
      final qr = await WeiboLogin(widget.store.httpClient).generate();
      if (!mounted) return;
      setState(() {
        _qr = qr;
        _status = 'waiting';
      });
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    } catch (_) {
      if (!mounted) return;
      setState(() => _status = 'error');
    }
  }

  Future<void> _tick() async {
    final qr = _qr;
    if (qr == null) return;
    final r = await WeiboLogin(widget.store.httpClient).poll(qr.qrid);
    if (!mounted) return;
    switch (r) {
      case 'waiting':
        setState(() => _status = 'waiting');
      case 'scanned':
        setState(() => _status = 'scanned');
      case 'expired':
        _poll?.cancel();
        setState(() => _status = 'expired');
      case 'error':
        _poll?.cancel();
        setState(() => _status = 'error');
      default:
        _poll?.cancel();
        await widget.store.setWeiboCookie(r);
        if (!mounted) return;
        Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = inkOf(context);
    final qr = _qr;
    final label = switch (_status) {
      'loading' => '正在生成二维码…',
      'waiting' => '用微博 App 扫码登录',
      'scanned' => '已扫码，请在手机上确认',
      'expired' => '二维码已过期',
      _ => '登录失败，请刷新重试',
    };
    return Padding(
      padding: const EdgeInsets.all(RssSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('微博扫码登录', style: TextStyle(fontSize: 16, color: t.ink)),
          const SizedBox(height: RssSpacing.md),
          if (qr != null)
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(8),
              child: Image.network(
                qr.imageUrl,
                width: 220,
                height: 220,
                fit: BoxFit.contain,
                loadingBuilder: (_, child, progress) => progress == null
                    ? child
                    : const SizedBox(
                        width: 220,
                        height: 220,
                        child: Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                errorBuilder: (_, _, _) => const SizedBox(
                  width: 220,
                  height: 220,
                  child: Center(child: Text('二维码加载失败')),
                ),
              ),
            )
          else
            const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            ),
          const SizedBox(height: RssSpacing.md),
          Text(label, style: TextStyle(fontSize: 13, color: t.inkMuted)),
          const SizedBox(height: RssSpacing.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (_status == 'expired' || _status == 'error')
                TextButton(onPressed: _start, child: const Text('刷新')),
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}