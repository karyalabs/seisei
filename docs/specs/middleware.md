# Provider middleware

Status: implemented in `packages/seisei/lib/src/retry.dart` and
`packages/seisei/lib/src/observe.dart`.

## Goal

Make a production provider stack out of small decorators: retry transient
failures, see every request for logs, traces and metrics, and count tokens,
without touching app code paths or each provider.

## Decorators

Each decorator implements `SeiseiProvider` and keeps the wrapped provider's
`id` and `availability()`, so it can go anywhere a provider goes: in a
`SeiseiClient`, in a `SeiseiRouter`, or around a router.

| API | Type | Does |
| --- | --- | --- |
| `provider.withRetry(policy)` | `RetryingProvider` | retries by `SeiseiErrorCode` |
| `provider.observe(onEvent)` | `ObservedProvider` | reports `ProviderEvent`s |
| `UsageMeter.record` | `ProviderEventCallback` | sums usage per provider id |

## RetryPolicy

One policy for every provider. Fields: `maxAttempts` (3, the first one
included), `initialDelay` (500 ms, doubling per attempt), `maxDelay` (20 s),
`jitter` (0.2: each backoff is shortened at random by up to 20 percent),
`retryOn`, and injectable `random` and `sleep` for tests.

- `delayAfter(attempt, retryAfter:)` returns the wait before the next
  attempt, or `null` to stop. A `Retry-After` hint replaces the backoff and
  is not jittered; a hint longer than `maxDelay` stops retrying.
- `retries(error)` accepts the codes in `retryOn`, by default `rateLimited`,
  `timeout`, `network` and `providerUnavailable`, the same codes as
  `SeiseiException.isRetryable`. `cancelled` and a used-up quota
  (`RateLimitedException.isQuota`) are never retried, even when listed. No
  other code is in the default list, because sending the same request again
  would fail the same way.
- HTTP providers (`OpenAiCompatibleProvider`, `OpenAiResponsesProvider`,
  `AnthropicProvider`, `GeminiProvider`) take the policy as `retry:`.
  `ModelHttpClient` in `seisei_http` maps a failure to its `SeiseiErrorCode`
  first and then asks the same policy, so both ways of retrying agree.

## RetryingProvider

- `generate` retries a `SeiseiException` that `retries` accepts, waiting
  `delayAfterError` in between, which reads the error's `retryAfter`.
- `stream` retries only until the first chunk, the same rule as
  `SeiseiRouter`; a failure after that reaches the listener.
- The request's `timeout` and `cancellation` cover every attempt and wait.
  Once either fires the request fails with it and is not retried.
- Wrapping a provider that already retries multiplies the attempts.

## ObservedProvider

Every request gets a `ProviderRequestStarted` and then exactly one
`ProviderRequestFinished` or `ProviderRequestFailed`, matched by
`requestId` (counting from 1 per observed provider). Events say whether the
request was streamed.

- `ProviderRequestFinished` carries `latency`, `usage` and `finishReason`.
  Its `providerId` is the response's, so around a router it names the
  provider that served the request. For a stream, usage and finish reason
  come from the last chunk that carried them.
- `ProviderRequestFailed` carries the `SeiseiException` (other errors are
  wrapped as `unknown` for the event and rethrown unchanged). A listener that
  cancels a stream is reported as `cancelled`.
- The callback runs synchronously. An error it throws goes to the current
  zone and never fails the request.

## UsageMeter

`record(event)` adds finished and failed requests to `UsageTotals`
(`requests`, `failures`, `inputTokens`, `outputTokens`) under the event's
provider id; start events are ignored and missing usage counts as zero. A
failed request counts as zero too, even when the provider billed for a reply
that did not decode.
`snapshot()` returns an unmodifiable copy, `total` the sum over providers,
and `reset()` clears them. There are no pricing tables.

## Composition

```dart
SeiseiRouter([
  apple.withRetry(const RetryPolicy(maxAttempts: 2)),
  OpenAiCompatibleProvider(model: model, retry: const RetryPolicy()),
], allowCloudFallback: true).observe(meter.record);
```

Retry inside the router, so each provider gets its retries before the
router falls back. Observe outside it for one event per app request; observe
each provider inside it as well to see every attempt the router made.
