## 0.3.0-dev.0

- Add `GeminiProvider`, a Seisei provider for the Google Gemini API: text,
  structured output through `responseJsonSchema`, SSE streaming with
  partial values and `outputOps`, and tool calls through
  `functionDeclarations`, with thought signatures replayed in tool loops.
- Map API failures to `SeiseiErrorCode`: `unauthorized`, `rateLimited` (with
  `RetryInfo` delays), `timeout`, `cancelled`, `refused` (safety finish
  reasons and blocked prompts) and `truncated`.
- Add `GeminiRetryPolicy` for rate limits and transient server errors.
