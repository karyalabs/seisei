## Unreleased

- Calls the system makes while the headless engine starts are kept (up to 16)
  instead of dropped.
- **Breaking:** `SeiseiFlutterIntentsRuntime` is now
  `MethodChannelAppActionBridge`, named like the other method channel
  classes. The channel name and the native
  `SeiseiFlutterIntentsEngineHost` are unchanged.
- **Breaking:** the Dart SDK lower bound is now `3.14.0` and the Flutter
  lower bound `3.50.0`, the first Flutter release with Dart 3.14, the floor
  of the shared `kiso` package.

## 0.3.0-dev.0

- Initial release. `SeiseiFlutterIntentsRuntime`, the iOS and macOS plugin
  and `SeiseiFlutterIntentsEngineHost` move here from `seisei_intents`, which
  is now pure Dart. Class names and the method channel name are unchanged.
  Native hosts import the Swift module `seisei_intents_flutter` instead of
  `seisei_intents`.
