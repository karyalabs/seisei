# seisei_android

Android on-device provider for Seisei: Gemini Nano through the
[ML Kit GenAI Prompt API](https://developers.google.com/ml-kit/genai/prompt/android/get-started).

This package is pure Dart. It holds `GeminiNanoProvider` and the
`GeminiNanoBackend` interface. In a Flutter app, add
`seisei_android_flutter` for the platform-channel backend.

- Provider id: `android_gemini_nano`. Inference stays on the device.
- Capabilities when available: structured generation, streaming, on-device
  inference and `seed`. No native tools, conversations or stop sequences;
  wrap the provider with `withEmulatedTools()` for both (see below).
- Unavailable reasons are stable strings: `android_unsupported_os`,
  `gemini_nano_unsupported_device`, `gemini_nano_not_downloaded`,
  `gemini_nano_downloading` and `aicore_not_ready`. A downloadable model is
  reported unavailable; call `provider.download()` from your own UI.
- Structured output is best effort, always validated. Gemini Nano takes no
  runtime JSON schema, so the schema goes in the prompt, the reply is
  validated against the `ObjectSchema`, and one retry carries the errors. A
  second bad reply fails with `SeiseiErrorCode.decodeFailed`. A reply cut off
  at the output limit fails with `truncated`, without a retry.
  Structured streams carry `partialValue` and `outputOps` as the reply
  arrives.
- `BUSY` is `rateLimited`, and the battery quota is `rateLimited` with
  `isQuota`. A request that is too large is `contextLengthExceeded`.
  Background use and other native errors are `providerUnavailable`. A router
  falls back on all of them. A request or reply that fails Google's policy
  check is `refused`, which a router does not send to another provider.
- Gemini Nano takes a temperature from 0 to 1; a higher one is sent as 1.

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_android/seisei_android.dart';

Future<String> summarise(GeminiNanoBackend backend, String note) async {
  final provider = GeminiNanoProvider(backend: backend);
  final availability = await provider.availability();
  if (availability.reason == GeminiNanoProvider.reasonNotDownloaded) {
    await provider.download().drain<void>();
  }
  final response = await SeiseiClient(provider: provider).generateText(
    'Summarise in one line: $note',
    privacyPolicy: PrivacyPolicy.onDeviceOnly,
  );
  return response.value;
}
```

## Tools and conversations

Gemini Nano has no tool calling. `withEmulatedTools()` from `seisei` turns
each run step into one structured generation, so `client.run` with tools
works on the device:

```dart
final provider = GeminiNanoProvider(backend: backend).withEmulatedTools();
final run = SeiseiClient(provider: provider).run(request, tools: [weather]);
```

The conversation so far, tool results included, goes into one prompt, so
keep tools few and their descriptions short. Small models pick better from
three tools than from ten.

