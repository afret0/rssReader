import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../data/bili_login.dart';
import '../state/app_store.dart';
import 'theme.dart';

Future<bool> showBiliLoginDialog(BuildContext context, AppStore store) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => Dialog(child: _BiliLoginBody(store: store)),
  );
  return ok == true;
}

class _BiliLoginBody extends StatefulWidget {
  final AppStore store;
  const _BiliLoginBody({required this.store});

  @override
  State<_BiliLoginBody> createState() => _BiliLoginBodyState();
}

class _BiliLoginBodyState extends State<_BiliLoginBody> {
  BiliQr? _qr;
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
      final qr = await BiliLogin(widget.store.httpClient).generate();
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
    final r = await BiliLogin(widget.store.httpClient).poll(qr.key);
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
        await widget.store.setBiliSessdata(r);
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
      'waiting' => '用哔哩哔哩 App 扫码登录',
      'scanned' => '已扫码，请在手机上确认',
      'expired' => '二维码已过期',
      _ => '生成二维码失败',
    };
    return Padding(
      padding: const EdgeInsets.all(RssSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('B站扫码登录', style: TextStyle(fontSize: 16, color: t.ink)),
          const SizedBox(height: RssSpacing.md),
          if (qr != null)
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(8),
              child: QrImageView(data: qr.url, size: 220),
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