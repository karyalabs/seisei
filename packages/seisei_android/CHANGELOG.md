## Unreleased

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
