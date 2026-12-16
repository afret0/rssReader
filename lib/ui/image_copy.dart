import 'dart:typed_data';

import 'image_copy_io.dart'
    if (dart.library.js_interop) 'image_copy_web.dart' as impl;

Future<void> writeClipboardImage(Uint8List bytes) =>
    impl.writeClipboardImagePlatform(bytes);
