import 'dart:math';

import 'package:seisei/seisei.dart';
import 'package:seisei_intents/src/action.dart';
import 'package:seisei_intents/src/bridge.dart';

/// Connects an [AppActionBridge] to Seisei runs.
extension AppActionBridgeTools on AppActionBridge {
  /// Tools for the actions a model may call: those exposed as
  /// [AppActionExposure.toolOnly] or [AppActionExposure.toolAndPlatform].
  ///
  /// Each tool carries its action's [AppActionDefinition.effect], invokes
  /// the action and returns its [AppActionResult.value]. The tool is named
  /// after the action's id, with an underscore for each character model APIs
  /// do not accept, so `notes.create` becomes `notes_create`. Names are cut
  /// to 64 characters, and one already taken gets a number.
  Future<List<Tool<Map<String, Object?>, Object?>>> tools() async {
    final names = <String>{};
    return [
      for (final action in await actions())
        if (action.exposure != AppActionExposure.platformOnly)
          Tool.json(
            name: _toolName(action.id, names),
            description: action.description,
            parameters: action.parameters,
            effect: action.effect,
            handler: (arguments) async {
              final result = await invoke(
                AppActionInvocation(id: action.id, arguments: arguments),
              );
              return result.value;
            },
          ),
    ];
  }
}

/// A tool name for [actionId] that is not in [taken] yet, and adds it.
String _toolName(String actionId, Set<String> taken) {
  final base = actionId.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
  for (var n = 1; ; n++) {
    final suffix = n == 1 ? '' : '_$n';
    final length = min(base.length, 64 - suffix.length);
    final name = '${base.substring(0, length)}$suffix';
    if (taken.add(name)) return name;
  }
}
