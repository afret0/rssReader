import 'dart:developer' as developer;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class SyntheticPaste {
  static const MethodChannel _channel =
      MethodChannel('onenote/synthetic_paste');

  static void install() {
    _channel.setMethodCallHandler((call) async {
      final intent = switch (call.method) {
        'paste' => const PasteTextIntent(SelectionChangedCause.keyboard),
        'selectAll' =>
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
        'copy' => CopySelectionTextIntent.copy,
        'cut' =>
          const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
        'undo' => const UndoTextIntent(SelectionChangedCause.keyboard),
        'redo' => const RedoTextIntent(SelectionChangedCause.keyboard),
        _ => null,
      };
      if (intent == null) {
        return;
      }
      final context =
          WidgetsBinding.instance.focusManager.primaryFocus?.context;
      if (context == null) {
        developer.log('skip, 合成按键无焦点节点, method: ${call.method}');
        return;
      }
      developer.log(
          'hit, 合成按键派发意图, method: ${call.method}, focus: ${context.widget.runtimeType}');
      Actions.maybeInvoke(context, intent);
    });
  }
}
