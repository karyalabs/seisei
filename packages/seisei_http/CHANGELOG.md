## 0.3.0-dev.0

- First release: the HTTP plumbing that `seisei_openai`, `seisei_anthropic`
  and `seisei_gemini` share.
- `ModelHttpClient` posts JSON and returns the reply whole (`post`) or as
  server-sent events (`postForEvents`). It retries under a `RetryPolicy`
  until the reply starts, stops on timeout or cancellation, and fails only
  with a `SeiseiException`.
- `HttpFailure` reads an error reply: its JSON `error` object, a
  `SeiseiErrorCode` for its status and the `Retry-After` hint.
- A key with characters HTTP does not allow fails with `unauthorized`, and
  the key is never put in the error.
- `serverSentData` decodes the `data` of server-sent events.
