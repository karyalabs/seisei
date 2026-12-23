## Unreleased

- Several backends can run at once. They share request ids and streams per
  channel, so one no longer cancels or hangs another.
- `availability()` reports unavailable instead of throwing
  `MissingPluginException` on a platform without the plugin.
- Refusals, rate limits, context limits and timeouts of iOS 27 and macOS 27
  keep their error code. They arrived as `generation_failed`, so a router
  could send a refused request to the cloud.
- A text stream no longer repeats the reply when a snapshot extends its last
  character, such as an emoji that gains a skin tone.
- The plugin no longer reads `mode` and `schemaPath`.
- `mode` and `schemaPath` are no longer sent to the plugin. The schema
  travels with the request.
- An unknown native stream event type fails the stream with kiso's
  `DecodeException` (at `/type`).
- **Breaking:** the Dart SDK lower bound is now `3.14.0` and the Flutter
  lower bound `3.50.0`, the first Flutter release with Dart 3.14, the floor
  of the shared `kiso` package.

## 0.3.0-dev.0

- Initial release. The Flutter plugin, its Swift sources and
  `MethodChannelAppleFoundationModelsBackend` move here from `seisei_apple`,
  which is now pure Dart. The method and event channel names are unchanged.
  Native failures now arrive as `AppleFoundationModelsBackendException`
  instead of `PlatformException`, and an unknown stream event type fails the
  stream with a `DecodeException`.
