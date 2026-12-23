## Unreleased

- Several backends can run at once. They share request ids and streams per
  channel, so one no longer cancels another or receives its text.
- The finish reason and the policy errors reach Dart.
- `download()` fails off Android instead of hanging, shares one download
  between listeners, and ends after an error.
- A hot restart stops the streams from before it, and a request cancelled
  right after it starts always answers.
- Seeds outside the range of a non-negative 32-bit integer are folded into it
  instead of being ignored or failing.
- The Gradle script sets the JVM target through `compilerOptions`, as Kotlin
  2.3 requires.
- **Breaking:** the Dart SDK lower bound is now `3.14.0` and the Flutter
  lower bound `3.50.0`, the first Flutter release with Dart 3.14, the floor
  of the shared `kiso` package.

## 0.3.0-dev.0

- Initial release: `MethodChannelGeminiNanoBackend` and the Kotlin plugin on
  `com.google.mlkit:genai-prompt:1.0.0` (status, download, warmup, generate,
  streaming and cancel).
