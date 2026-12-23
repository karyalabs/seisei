# OpenAI-compatible provider

Status: implemented in `packages/seisei_openai` (issue #4).

## Goal

Give apps on Android, web, Windows, and Linux a working provider. One
provider speaking the OpenAI chat completions protocol covers OpenAI, Azure
OpenAI, OpenRouter, Ollama, and LM Studio.

## Package

`seisei_openai` is pure Dart and is built on `seisei_http`. It exports
`OpenAiCompatibleProvider`, `OpenAiResponsesProvider`,
`OpenAiJsonSchemaEncoder`, `OpenAiCompletion` and `OpenAiApiError`. This spec
covers the chat completions provider.

## Configuration

- `model` (required), `baseUrl` (default `https://api.openai.com/v1`),
  optional `apiKey` sent as `Authorization: Bearer`, extra `headers`, and
  extra `queryParameters`. Requests go to `{baseUrl}/chat/completions`.
- `capabilities` defaults to structured generation, streaming, tool calling,
  multi-turn, stop sequences, seed and image input. Remove what the model
  lacks.
- `runsOnDevice` (default false) says the server runs on this device and
  asserts a loopback `baseUrl`. Only then does the provider report
  `onDeviceInference`.
- `retry` takes a `RetryPolicy`; see [middleware.md](middleware.md).
- `headersProvider` returns headers for each attempt, such as a short-lived
  token.
- `strictSchemas` (default true) controls OpenAI strict mode.
- `availability()` checks configuration only. It does not probe the network,
  so routing stays cheap; network and HTTP failures surface from `generate`
  and `stream`.

## Privacy

Without `runsOnDevice` the provider serves only `PrivacyPolicy.cloudAllowed`.
`onDeviceOnly` and `onDevicePreferred` throw `PrivacyPolicyRejectedException`
before any bytes leave the device, so a request reaches a cloud model only
when the app opted in for that request.

## Request mapping

Since `0.3.0-dev.0` the request is provider-neutral (see
[portable-requests.md](portable-requests.md)):

| Request field | Chat completions body |
| --- | --- |
| `instructions` | a leading `system` message |
| `messages` | `messages`; assistant tool calls become `tool_calls`, tool results become `tool` messages |
| `schema` | `response_format` (`json_schema`) |
| `options.temperature` | `temperature` |
| `options.maxOutputTokens` | `max_completion_tokens` on `api.openai.com` and Azure's `/openai/v1`, `max_tokens` elsewhere, or `outputLimitField` |
| `options.stopSequences` | `stop` |
| `options.seed` | `seed` |
| `tools` | `tools` (function tools) |

`OpenAiCompatibleProvider.requestOptionsMetadataKey`
(`seisei.openai.requestOptions`) in `GenerationRequest.metadata` is merged
into the body first, for fields Seisei has no typed option for.

## Structured output

`OpenAiJsonSchemaEncoder` maps `ObjectSchema` to JSON Schema:

- Objects set `additionalProperties: false`. Nested objects are inlined, not
  placed in `$defs`, because several compatible servers only handle inline
  schemas.
- Strings, integers, numbers, booleans, and nulls map to their JSON types with
  `enum`, `pattern`, `minimum`, `maximum`, `minItems`, and `maxItems`.
- Unions map to `anyOf`. Discriminated unions map to `anyOf` of objects whose
  discriminator field is a single-value string `enum`.
- In strict mode every property is required and optional fields that do not
  already accept null become `anyOf: [field, {type: null}]`. A `null` in the
  reply for such a field reads as absent, so the decoder sees the same object
  as from any other provider.

The reply is parsed as JSON, checked against the request's schema, and then
passed to `GenerationRequest.decode`. Parse or validation failures throw
`SeiseiException(decodeFailed)`. Without a schema the decoder receives the reply text.

## Streaming

`stream` sends `stream: true` and reads `text/event-stream` until `[DONE]` or
the end of the body.

- Each content delta yields a chunk with `delta`.
- With a response schema, a per-stream parser consumes each new delta
  (open strings and containers are closed; trailing keys, commas, and partial
  literals are dropped). Changes since the last snapshot become
  `outputOps` via kiso's `diffJson`, and `partialValue` is set
  when the snapshot decodes. An unfinished key or pending value keeps
  earlier fields visible regardless of length. Snapshot maps and lists
  are read-only and may share closed subtrees across chunks. Decoders
  that mutate collections should copy them first. Invalid syntax can stop
  previews for that stream. Final validation always uses the full original
  response, never the preview.
- The terminal chunk has `isDone`, the decoded `value`, and an
  `OpenAiCompletion` as `rawValue`.
- An `error` event fails like an error status, by its code (see Errors).

## Tools

`ToolDefinition`s become `{type: function, function: {name, description,
parameters}}`; an empty parameter map is sent as an empty object schema.
Tool calls, including streamed argument fragments, are assembled into
`ToolCall`s with JSON-decoded arguments and exposed on
`GenerationResponse.toolCalls` and the final chunk's `toolCalls`. A request
with tools requires `ModelCapability.toolCalling`. When the model only calls
tools, the response has no value and the decoder does not run.

## Errors

| Failure | Error |
| --- | --- |
| Unreachable server, or a connection lost during the reply | `network` |
| 401, 402, 403 (so also a missing key), `invalid_api_key`, `token_expired`, or a failing `headersProvider` | `unauthorized` |
| 429, `rate_limit_exceeded` | `rateLimited`, with `Retry-After` |
| `insufficient_quota`, or the ChatGPT plan limit | `rateLimited` with `isQuota` |
| `context_length_exceeded`, llama.cpp's `exceed_context_size_error` | `contextLengthExceeded` |
| a safety policy: `content_filter` (Azure), `content_policy_violation`, `image_content_policy_violation`, `cyber_policy`, `bio_policy`, `misalignment_policy_violation` | `refused` |
| any other 4xx | `invalidRequest` |
| 408, 504 | `timeout` |
| any other status, or an error without one | `providerUnavailable` |
| a refusal, or an empty content-filter reply | `refused` |
| a structured reply cut off by the output limit | `truncated` |
| malformed response JSON or structured reply | `decodeFailed` |
| malformed tool arguments | no error: the call has an `argumentsError` for the model |

The API's error code wins over the status. When `code` is a number, as in
llama.cpp and OpenRouter, it only repeats the status, so `type` is read instead.
The `source` is an `OpenAiApiError` when the server sent an error.
`SeiseiRouter` falls back on all of these except `refused`.

## Validation

Tests run against a local `HttpServer` fake and never use the network.
`dart tool/validate.dart --local-ollama` runs
`packages/seisei_openai/example/ollama_smoke.dart` against a local Ollama
server; it is not a CI gate.
