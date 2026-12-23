# seisei_gemini

Google Gemini API provider for
[Seisei](https://github.com/karyalabs/seisei). It covers text, structured
output, streaming and tool calling with Gemini models. It is pure Dart, so
it works on every platform Flutter and Dart run on, and pairs with the
on-device Gemini Nano provider in `seisei_android`.

## Getting started

[Add `seisei` and `seisei_gemini` from git](../../README.md#install-from-git).

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_gemini/seisei_gemini.dart';

Future<void> main() async {
  final provider = GeminiProvider(
    model: 'gemini-3.8-flash',
    // The user's own key, from your app's settings or secure storage.
    apiKey: const String.fromEnvironment('GEMINI_API_KEY'),
    retry: const RetryPolicy(),
  );
  final client = SeiseiClient(provider: provider);

  const summary = ObjectSchema(
    name: 'Summary',
    required: {'title': StringSchema(), 'points': ListSchema(StringSchema())},
  );
  final reply = await client.generateStructured(
    prompt: 'Summarise: typed AI contracts keep apps honest.',
    schema: summary,
    fromJson: (json) => json['title']! as String,
    privacyPolicy: PrivacyPolicy.cloudAllowed,
  );
  print(reply.value);
  provider.close();
}
```

`model` is required: pick a current model name from Google's model list.
`stream` yields text deltas, partial values and `outputOps` for schema
requests, and tool calls on the final chunk.

## Notes

- **Cloud only.** Requests must use `PrivacyPolicy.cloudAllowed`; the
  provider never reports `ModelCapability.onDeviceInference`.
- **API key.** It is sent in the `x-goog-api-key` header and never logged
  or put in an error message. A key compiled into an app can be extracted,
  so ship the user's own key or route through a backend you control
  (`baseUrl`, which defaults to the `v1beta` API).
- **Requests.** `instructions` and system messages become
  `systemInstruction`; assistant turns use the `model` role and tool results
  go back as `functionResponse` parts. A schema is sent as
  `generationConfig.responseJsonSchema` with `responseMimeType:
  application/json`, and the reply is validated against it. Tools are sent
  as `functionDeclarations` with `parametersJsonSchema`.
- **Options.** `temperature`, `maxOutputTokens`, `stopSequences` and `seed`
  map to the `generationConfig` fields of the same names.
- **Extra fields.** Put fields Seisei has no typed option for, such as
  `safetySettings`, `toolConfig` or `generationConfig.thinkingConfig`, under
  `GeminiProvider.requestOptionsMetadataKey` in the request metadata.
- **Images.** Images on user messages are sent before the text: bytes as
  `inlineData`, URLs as `fileData`. The API wants a media type for a URL, so
  it is guessed from the file extension (`image/jpeg` without one); send
  bytes when that would be wrong. GIF images fail with `invalidRequest`.
- **Tool loops.** Gemini 3 and later reject function calls sent back
  without their thought signatures. The provider keeps the parts of recent
  function-calling replies and replays them unchanged. Calls it no longer
  has, such as history restored from storage, are sent with
  `GeminiProvider.fallbackThoughtSignature`, the value Google documents for
  history it did not produce. When the API gives a call no id, the provider
  makes one up and never sends it back.
- **Errors.** HTTP 401 and 403 and missing or invalid keys are `unauthorized`,
  429 is a `RateLimitedException` with `retryAfter` from the `RetryInfo` detail
  and `isQuota` for a per-day quota or used-up credit (402), a prompt over the
  token limit is `contextLengthExceeded`, other rejected requests are
  `invalidRequest`, no or a lost connection is `network`, safety finish reasons
  and blocked prompts are `refused`, a structured reply, tool call or empty
  reply cut off by `MAX_TOKENS` is `truncated`, a malformed one is
  `decodeFailed`, and a failing API or a reply with nothing in it is
  `providerUnavailable`. `retry:` retries `network`, `timeout`, `rateLimited`
  (not a used-up quota) and `providerUnavailable`.
