# Runs, events and typed tools

Status: implemented on the `rebuild` branch (board issue #57).

## Why

`runTools` looped inside one method call. Nobody could watch it, approve a
call mid-run, stop it, or replay it in a test, and tools were untyped maps.

## Shape

- `SeiseiClient.run(request, tools:, approval:, maxSteps:)` returns a
  `Run<T>` that starts at once. `run.events` replays every event so far to
  each listener, then follows live events until `RunFinished` or
  `RunFailed`. `run.result` is the decoded answer.
- Each generation streams through `SeiseiProvider.stream`. Text arrives as
  `TextDelta`, structured output as `OutputPatch` (kiso value patch ops),
  and every generation ends with `StepFinished` carrying its tool calls or
  its raw JSON output, the finish reason and the token usage. A finish reason
  of `length` on an answer means it was cut off; tool calls in such a reply
  are not run, and the run fails with `truncated`.
- For each tool call: `ToolRequested`, then `ApprovalNeeded` and
  `ApprovalDecided` when the policy asks or denies, then `ToolFinished` with the
  result the model sees. Arguments are checked before approval is asked, so
  nobody approves a call that cannot run. When the model writes arguments that
  are not JSON, the call has an `argumentsError`. Unknown tools, invalid arguments,
  denied calls and anything a handler throws, `Error`s included, become error
  results so the model can recover and a run never hangs on a tool.
- `run.cancel()` fails the run with `cancelled` and releases any waiting
  approval. No tool starts after it. A handler that is already running keeps
  going, but the run does not wait for it. Cancelling the request's own
  `CancellationToken` does the same.
- `run.decide` returns `false` when the call is no longer waiting.
  `run.pendingApprovals` lists the waiting `ToolCall`s.
- `RunFailed` has the exception's `code`, `message`, `isRetryable`, `isQuota` and
  `retryAfter`, so a UI needs only the events.
- Passing `maxSteps` generations while still calling tools fails with
  `toolStepLimitExceeded`. A failure that is not a `SeiseiException`, such as
  a bug in a provider, ends the run with `unknown` and the error as `source`.

## Tools and effects

`Tool<I, O>` has a name (1 to 64 letters, digits, `_` or `-`), a description, an input `ObjectSchema`, a `decode`
from JSON, an optional `encode` to JSON, a handler and an `Effect`: `read`,
`write` or `external`. `ApprovalPolicy(ask:, deny:)` works on effects;
`deny` wins over `ask`. `ApprovalPolicy.standard` (the default) asks before
`write` and `external`; the app answers with
`run.decide(callId, ApprovalDecision.approve())` or `.deny(reason:)`.

## Log format

`run.log.toJson()` is the shared envelope:

```json
{ "format": "seisei.run_log", "version": 2, "body": { "events": [] } }
```

`RunLog.jsonFormat` is a kiso `JsonFormat`. Each event is an object with a
snake_case `type`; an `output_patch` event carries `ops`, RFC 6902 ops with
JSON Pointer paths (`{"op": "add", "path": "/tags/-", "value": "a"}`).
Decoding is strict: an unknown format, event type, effect or error code
throws kiso's `DecodeException` (`invalid`) with a JSON Pointer to the bad
value, and any version but 2 throws it with `unsupported_version`.

`seisei_test`'s `replayRun(log, start)` runs a new run against a
`ReplayProvider` that answers step `n` with step `n` of the log, and answers
approvals as the log did. When a call id repeats, its decisions are used in
order. A step that failed fails again with the recorded code and message, and a
cancelled run is cancelled after the same event. Tools run for real, so a replay
checks the app's tool code against a recorded model.

## Moving to kiso

Done. Schemas (`Schema`, `ObjectSchema`, `SchemaError`), value patches
(`ValueOp`, `diffJson`, `applyValueOps`), the envelope codec and
`DecodeException` come from the shared `kiso` package and are re-exported by
`package:seisei/seisei.dart`. `OutputPatch` carries `ValueOp`s, the log is a
`JsonFormat` at version 2, and version 1 logs (unreleased) are not read.
Model output that fails its schema is still a `SeiseiException` with
`decodeFailed`; only wire and log decoding throws `DecodeException`.
