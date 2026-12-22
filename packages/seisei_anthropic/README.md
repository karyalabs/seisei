# seisei_anthropic

Anthropic Messages API provider for
[Seisei](https://github.com/karyalabs/seisei). It covers text, structured
output, streaming and tool calling with Claude models. It is pure Dart, so it
works on every platform Flutter and Dart run on.

## Getting started

[Add `seisei` and `seisei_anthropic` from git](../../README.md#install-from-git).

```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_anthropic/seisei_anthropic.dart';

final provider = AnthropicProvider(
  model: 'claude-sonnet-5-5',
  // The user's own key, from your app's settings or secure storage.
  apiKey: userApiKey,
  retry: const RetryPolicy(),
);
final client = SeiseiClient(provider: provider);

final reply = await client.generate(
  GenerationRequest.text(
    'Summarise this note in one line.',
    privacyPolicy: PrivacyPolicy.cloudAllowed,
  ),
);
```

Set `GenerationRequest.schema` for structured output: the provider sends it
as `output_config.format` and validates the reply against it. `stream`
yields text deltas, partial values for schema requests, and tool calls on the
final chunk.

## Notes

- **Cloud only.** Requests must use `PrivacyPolicy.cloudAllowed`; the
  provider never reports `ModelCapability.onDeviceInference`.
- **API key.** It is sent in the `x-api-key` header and never logged or put
  in an error message. A key compiled into an app can be extracted, so ship
  the user's own key or route through a backend you control (`baseUrl`).
- **Options.** `maxOutputTokens` maps to `max_tokens` (default 16000) and
  `stopSequences` to `stop_sequences`. `temperature` and `seed` are not sent:
  API version `2026-10-21` rejects sampling parameters.
- **Extra fields.** Put fields Seisei has no typed option for, such as
  `thinking` or `output_config.effort`, under
  `AnthropicProvider.requestOptionsMetadataKey` in the request metadata.
- **Images.** Images on user messages are sent as `image` blocks before the
  text: bytes as a `base64` source, URLs as a `url` source. The provider
  reports `ModelCapability.imageInput`.
- **Tool loops.** The provider keeps the content of recent tool-calling
  replies, `thinking` blocks included, and sends it back unchanged when the
  conversation repeats those calls. The API only takes `thinking` after the
  exact prompt it was made for, so when older turns were trimmed or the tools
  or instructions changed, the replies are sent without it.
- **Usage.** `inputTokens` is the whole prompt, tokens written to and read from
  the prompt cache included. `AnthropicProvider.usageMetadataKey` in the
  response metadata has the split.
- **Errors.** A missing key, HTTP 401 and 403 and billing errors are
  `unauthorized`, 429 is a `RateLimitedException` with `retryAfter`, or with
  `isQuota` when a spend limit is reached, a prompt that is too long is
  `contextLengthExceeded`, other rejected requests are `invalidRequest`, no or a
  lost connection is `network`, `stop_reason: refusal` is `refused`, a
  structured reply or tool call cut off by `max_tokens` is `truncated`,
  `stop_reason: schema_enforcement_failed` is `decodeFailed`, and an overloaded
  or failing API is `providerUnavailable`. `retry:` retries `network`,
  `timeout`, `rateLimited` and `providerUnavailable`.
