## Unreleased

- A missing API key fails with `unauthorized` instead of `providerUnavailable`.
- `usage.inputTokens` includes the tokens written to and read from the prompt
  cache.
- Contract and linked-organization spend limits set
  `RateLimitedException.isQuota`, and a refusal in the middle of a streamed
  tool call is `refused` instead of `decodeFailed`.
- **Breaking:** failures use seisei's new codes. No connection, or a stream
  that ends without a stop reason, is `network`; `invalid_request_error`,
  `not_found_error` and `request_too_large` are `invalidRequest`; a prompt
  that is too long is `contextLengthExceeded`. These were
  `providerUnavailable`. `billing_error` is `unauthorized`.
- `RetryPolicy` decides by `SeiseiErrorCode`, as `withRetry` does, instead of
  by HTTP status. `retryOn` now applies. Overload (HTTP 529) is
  `providerUnavailable` and still retried.
- The provider is built on the new `seisei_http` package.
- A tool call cut off by `max_tokens` fails with `truncated`, and
  `schema_enforcement_failed` with `decodeFailed`, instead of being returned.
- `thinking` is no longer replayed after a changed prompt, such as a trimmed
  conversation, which the API rejects.
- A reached spend limit sets `RateLimitedException.isQuota`.
- **Breaking:** `AnthropicRetryPolicy` is gone. `retry:` takes seisei's
  `RetryPolicy`, which adds jitter (default 0.2; pass `jitter: 0` for the
  old exact backoff) and an injectable `sleep`.
- Image input: images on user messages are sent as `image` blocks (a
  `base64` or `url` source) before the text, and the provider reports
  `ModelCapability.imageInput`.

- **Breaking:** structured output schemas are kiso `ObjectSchema`s. Invalid
  replies, tool input and decoder failures throw `SeiseiException` with
  `decodeFailed`, and streamed chunks carry `outputOps` instead of
  `structuredPatches`.
- **Breaking:** the Dart SDK lower bound is now `3.14.0`, the floor of the
  shared `kiso` package.

## 0.3.0-dev.0

- Add `AnthropicProvider`, a Seisei provider for the Anthropic Messages API:
  text, structured output through `output_config.format`, SSE streaming
  with partial values, and tool calls mapped to `ToolDefinition`,
  `ToolCall` and `ToolResult`.
- Map API failures to `SeiseiErrorCode`: `unauthorized`, `rateLimited` (with
  `retry-after`), `timeout`, `cancelled`, `refused` (`stop_reason:
  refusal`) and `truncated` (`max_tokens` before the reply was complete).
- Add `AnthropicRetryPolicy` for rate limits and overloaded or transient
  server errors.
