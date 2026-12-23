## Unreleased

- A tool call without an id, as some local servers send, gets a unique one.
- When a server puts the HTTP status in the error's `code`, as llama.cpp does,
  its `type` is read instead, so a prompt that is too long for llama.cpp is
  `contextLengthExceeded`.
- A request a safety policy stopped, such as `cyber_policy` or Azure's
  `content_filter`, fails with `refused`. Image and account errors inside a
  stream are no longer reported as retryable.
- `OpenAiResponsesProvider` leaves `commentary` messages out of structured
  output, and sends each message's `phase` back with its tool calls.
- `OpenAiResponsesProvider` sends a reasoning model's encrypted reasoning back
  with its tool calls, as OpenAI recommends.
- **Breaking:** the deprecated `responseSchemaMetadataKey`,
  `systemPromptMetadataKey`, `toolCallsMetadataKey` and `requestMetadata(...)`
  are gone. Use `GenerationRequest.schema`, `instructions` and
  `GenerationResponse.toolCalls`. Extra body fields go in the request's
  `metadata` under `OpenAiCompatibleProvider.requestOptionsMetadataKey`.
- **Breaking:** failures use seisei's new codes. An unreachable server or a
  lost connection is `network`, a rejected request
  `invalidRequest`, and `context_length_exceeded` is
  `contextLengthExceeded`. These were `providerUnavailable`.
- `insufficient_quota` and the ChatGPT plan limit set
  `RateLimitedException.isQuota`, and are never retried.
- `RetryPolicy` decides by `SeiseiErrorCode`, as `withRetry` does, instead of
  by HTTP status. `retryOn` now applies.
- `maxOutputTokens` is sent as `max_completion_tokens` to `api.openai.com`,
  its regional hosts and Azure's `/openai/v1` API, which newer models require,
  and as `max_tokens` to every other server. `outputLimitField` overrides it.
- A tool call cut off by the output limit fails with `truncated` instead of
  being returned with missing arguments, and so does an empty reply.
- OpenAI's credit, spend and usage limit codes set `isQuota`. Errors nested in
  a Responses `error` event keep their code.
- Replies whose `content` is a list of parts, as Mistral sends, are read, and
  text next to a tool call no longer fails a request with a schema.
- Add `OpenAiResponsesProvider.usesChatGptPlan`, which leaves out the options
  OpenAI rejects on requests billed to a ChatGPT plan.
- Failures from both providers have an `OpenAiApiError` as their source when
  the server sent an error.
- A chat completions stream that closes with neither a `finish_reason` nor
  `[DONE]` fails with `network` instead of passing a cut-off reply on as
  complete.
- The provider is built on the new `seisei_http` package.
- **Breaking:** `OpenAiRetryPolicy` is gone. `retry:` takes seisei's
  `RetryPolicy`, which adds jitter (default 0.2; pass `jitter: 0` for the
  old exact backoff) and an injectable `sleep`.
- Image input: `OpenAiCompatibleProvider` sends images as `image_url`
  parts and `OpenAiResponsesProvider` as `input_image` parts (bytes as a
  base64 `data:` URL). Both report `ModelCapability.imageInput` by default;
  remove it from `capabilities` for a text-only model.

- `OpenAiResponsesProvider` for the Responses API (`POST /responses`). It
  streams over the wire, sends `store: false` by default, and supports
  structured output, function tools and multi-turn input. A
  `headersProvider` can supply a fresh token per request, which is how
  `seisei_chatgpt` bills a person's ChatGPT plan.
- **Breaking:** `OpenAiJsonSchemaEncoder` takes kiso's `ObjectSchema` and
  builds on `toJsonSchema()`. In strict mode it sends `wireSchema` (optional
  fields required and nullable), and a `null` in the reply for a field that
  is optional but not nullable reads as absent. Object properties keep their
  declared order: required fields, then optional.
- **Breaking:** invalid structured replies, tool arguments and decoder
  failures throw `SeiseiException` with `decodeFailed` instead of
  `DecodeException`. Streamed chunks carry `outputOps` instead of
  `structuredPatches`.
- **Breaking:** the Dart SDK lower bound is now `3.14.0`, the floor of the
  shared `kiso` package.

## 0.3.0-dev.0

`0.2.0-dev.0` was never published, so this is the first release with the
changes listed under it too.

- Send `GenerationRequest.messages`, `instructions`, `schema` and
  `options` (`temperature`, `max_tokens`, `stop`, `seed`), including
  assistant tool calls and tool results.
  ([#23](https://github.com/karyalabs/seisei/issues/23),
  [#24](https://github.com/karyalabs/seisei/issues/24))
- Return tool calls on `GenerationResponse.toolCalls` and the final stream
  chunk. A reply that only calls tools is a `GenerationResponse.toolCalls`
  and no longer passes `null` to the decoder.
  ([#25](https://github.com/karyalabs/seisei/issues/25))
- Report `multiTurn`, `stopSequences` and `seed` by default.
- Deprecate `responseSchemaMetadataKey`, `systemPromptMetadataKey`,
  `toolCallsMetadataKey` and the `responseSchema` and `systemPrompt`
  arguments of `requestMetadata`. They still work in this release and are
  removed in `0.4.0`. `requestOptions` stays for body fields without a typed
  option.
- Map failures to typed errors ([#27](https://github.com/karyalabs/seisei/issues/27)): HTTP 401 and 403 are
  `unauthorized`, 429 is a `RateLimitedException` with `Retry-After`, 408
  and 504 are `timeout`, a refusal or an empty content-filter reply is
  `refused`, a structured reply cut off by `max_tokens` is `truncated`, a
  connection lost mid-stream is `providerUnavailable`, and decoder errors
  become `DecodeException`.
- Honour `GenerationRequest.timeout` and `cancellation` by aborting the HTTP
  request. Requires `http` 1.5.0 or newer. ([#28](https://github.com/karyalabs/seisei/issues/28))
- Report `finishReason` and token `usage` on responses and the final
  chunk.
- Add `runsOnDevice` for servers on the same device, such as Ollama or LM
  Studio on loopback. The provider then reports `onDeviceInference` and
  serves `onDeviceOnly` and `onDevicePreferred` requests; it asserts that
  the base URL is a loopback address. ([#29](https://github.com/karyalabs/seisei/issues/29))
- Add `headersProvider`, called before each request, for short-lived tokens
  from your backend, and `OpenAiRetryPolicy` (`retry:`) for rate limits and
  transient server errors. Streams request token usage
  (`stream_options.include_usage`; turn off with `streamUsage: false`). The
  README now shows a backend proxy instead of a key compiled into the app.
  ([#32](https://github.com/karyalabs/seisei/issues/32))

## 0.2.0-dev.0

- Add `OpenAiCompatibleProvider`, a `SeiseiProvider` for OpenAI-compatible
  chat completions endpoints (OpenAI, Azure OpenAI, OpenRouter, Ollama,
  LM Studio) with a configurable base URL, API key, headers, and query
  parameters.
- Map `ObjectSchema` to `json_schema` response formats through
  `OpenAiJsonSchemaEncoder`, and validate replies before decoding. Schema and
  field descriptions are forwarded as JSON Schema `description`.
- Stream server-sent events into `GenerationChunk`s with text deltas,
  structured patches, and partial values for schema-backed requests.
- Map `ToolDefinition`s to function tools and return `ToolCall`s through
  `OpenAiCompletion`.
- Report cloud-only capabilities and serve only `PrivacyPolicy.cloudAllowed`
  requests.
