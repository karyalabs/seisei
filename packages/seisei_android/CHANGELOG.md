## Unreleased

- **Breaking:** `GeminiNanoBackend.generate` and `stream` return
  `GeminiNanoReply`s with the text and the finish reason instead of strings.
  A reply cut off at the output limit has `FinishReason.length`, and a
  structured or empty one fails with `truncated`, without a retry.
- **Breaking:** requests and replies that fail Google's policy check are
  `refused`, so a router no longer passes them to another provider.
  `REQUEST_TOO_SMALL` is `invalidRequest`. All were `providerUnavailable`.
- **Breaking:** `GenerationResponse.rawValue` is the reply's text, also for
  structured output. `JsonStructuredOutput.parse` is replaced by
  `extractObject`.
- A temperature above 1 is sent as 1, the most ML Kit takes.
- **Breaking:** native errors map to more precise codes. `BUSY` is
  `rateLimited`, `PER_APP_BATTERY_USE_QUOTA_EXCEEDED` is `rateLimited` with
  `isQuota`, `REQUEST_TOO_LARGE` is `contextLengthExceeded` and `CANCELLED`
  is `cancelled`. All were `providerUnavailable`.
- Structured streams carry `partialValue` and `outputOps` while the reply is
  being written.
- `GeminiNanoProvider.capabilities` is unmodifiable.
- Runs with tools work through `provider.withEmulatedTools()` from
  `seisei`.
- **Breaking:** structured output uses kiso's `ObjectSchema`, sent in the
  prompt with `toJsonSchema()`. `JsonStructuredOutput.encodeSchema` is gone,
  and `parse` throws `SeiseiException` with `decodeFailed` instead of
  `DecodeException`.
- **Breaking:** the Dart SDK lower bound is now `3.14.0`, the floor of the
  shared `kiso` package.

## 0.3.0-dev.0

- Initial release: `GeminiNanoProvider`, the `GeminiNanoBackend` interface,
  and JSON-prompted structured output validated against `ObjectSchema` with
  one retry.
