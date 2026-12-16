import 'dart:io';
import 'dart:typed_data';

import 'package:pasteboard/pasteboard.dart';

Future<void> writeClipboardImagePlatform(Uint8List bytes) {
  if (Platform.isLinux) {
    return Future<void>.error(
        UnsupportedError('pasteboard writeImage unsupported on linux'));
  }
  return Pasteboard.writeImage(bytes);
}
