## 0.3.0-dev.0

- Add `GeminiProvider`, a Seisei provider for the Google Gemini API: text,
  structured output through `responseJsonSchema`, SSE streaming with
  partial values and `outputOps`, and tool calls through
  `functionDeclarations`, with thought signatures replayed in tool loops.
- Images on user messages are sent as `inlineData` (bytes) or `fileData`
  (URLs) parts before the text, and the provider reports
  `ModelCapability.imageInput`.
- Map API failures to `SeiseiErrorCode`: `unauthorized` (a missing key
  included), `rateLimited` (with
  `RetryInfo` delays, and `isQuota` for a per-day quota or used-up credit), `timeout`,
  `cancelled`, `refused` (safety finish reasons and blocked prompts),
  `truncated`, `contextLengthExceeded`, `invalidRequest` and `network`.
- `retry:` takes seisei's `RetryPolicy`.
