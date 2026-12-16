import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'dart:ui' as ui;

@JS('ClipboardItem')
extension type _ClipboardItem._(JSObject _) implements JSObject {
  external factory _ClipboardItem(JSObject data);
}

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external factory _Blob(JSArray<JSAny> parts, JSObject options);
}

extension type _Clipboard._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> write(JSArray<_ClipboardItem> items);
}

extension type _Navigator._(JSObject _) implements JSObject {
  external _Clipboard get clipboard;
}

extension type _Global._(JSObject _) implements JSObject {
  external _Navigator get navigator;
}

Future<void> writeClipboardImagePlatform(Uint8List bytes) async {
  final png = await _asPng(bytes);
  final options = (<String, String>{'type': 'image/png'}).jsify() as JSObject;
  final blob = _Blob(<JSAny>[png.toJS].toJS, options);
  final data = JSObject();
  data['image/png'] = blob;
  await _Global._(globalContext)
      .navigator
      .clipboard
      .write(<_ClipboardItem>[_ClipboardItem(data)].toJS)
      .toDart;
}

Future<Uint8List> _asPng(Uint8List bytes) async {
  const magic = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  var isPng = bytes.length >= magic.length;
  for (var i = 0; isPng && i < magic.length; i++) {
    isPng = bytes[i] == magic[i];
  }
  if (isPng) {
    return bytes;
  }
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
  frame.image.dispose();
  codec.dispose();
  if (data == null) {
    throw StateError('png encode failed');
  }
  return data.buffer.asUint8List();
}
