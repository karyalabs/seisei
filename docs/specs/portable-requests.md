# Portable requests, tool calling and streaming routing

**Status:** implemented in `0.3.0-dev.0`
([#23](https://github.com/karyalabs/seisei/issues/23) to
[#26](https://github.com/karyalabs/seisei/issues/26)).

## Goal

One `GenerationRequest` must run on any provider a `SeiseiRouter` picks. Before
this change the schema, the system prompt and sampling options lived in
provider-specific metadata keys, so a request built for one provider produced
unstructured output on another.

## Request

`GenerationRequest.text` and `GenerationRequest.structured` build the common
requests; `SeiseiClient.generateText` and `generateStructured` build and send
them. `GenerationRequest` holds:

- `messages`: a non-empty list of `GenerationMessage`s with a
  `GenerationRole` (`system`, `user`, `assistant`, `tool`). The `prompt:`
  constructor is a single-turn shortcut; `prompt` returns the last user
  message. User messages can carry images; see [image-input.md](image-input.md).
- `instructions`: system instructions sent before the messages.
- `schema`: an optional `ObjectSchema`. Providers send it in their own format
  and validate the reply against it before `decode` runs.
- `options`: `GenerationOptions` with `temperature`, `maxOutputTokens`,
  `stopSequences` and `seed`.
- `tools`, `capabilities`, `privacyPolicy`, `metadata` and `decode`, as
  before. `capabilities` is empty by default; it is for a need the request
  does not imply.
- `timeout` and `cancellation`.

`requiredCapabilities` adds what the request implies to `capabilities`:
`structuredGeneration` for a schema, `toolCalling` for tools, `multiTurn` for
more than one non-system message, `imageInput` for images, and
`stopSequences` and `seed` for those options. Routers and providers check `requiredCapabilities`, so a provider
that cannot honour part of a request is skipped or fails with
`unsupportedCapability`; it never ignores it. Temperature and the output
limit are best effort and need no capability; Anthropic's API, for example,
no longer accepts a temperature, so that provider does not send it.

## Tool calling

- A reply that only calls tools is `GenerationResponse.toolCalls(...)`:
  `hasValue` is `false` and reading `value` throws a `StateError`. Replies
  with a value can also carry `toolCalls`. Streams put completed calls on the
  final chunk.
- Results go back as `GenerationMessage.toolResult(ToolResult(...))`, after
  an `assistant` message that repeats the calls.
- `SeiseiClient.run(request, tools:, approval:, maxSteps:)` runs the loop as
  a `Run`. See [runs.md](runs.md).
- Tool names are 1 to 64 letters, digits, `_` or `-`, which every model API
  accepts. `Tool` throws an `ArgumentError` for any other name.
- `seisei_intents` turns tool-callable app actions into `Tool`s with
  `AppActionBridge.tools()`. Each carries the action's `effect` and is named
  after the action id with other characters replaced by `_`
  (`notes.create` becomes `notes_create`).

## Router

`SeiseiRouter` implements `SeiseiProvider`. `availability()` is available when
any provider is; its capabilities are the union of the available providers',
with `onDeviceInference` only when every available provider runs on device.
`stream` applies the same availability, capability and privacy checks as
`generate`, adds `streaming` to the required capabilities, and falls back to
the next provider only until the first chunk is emitted. After that, errors
reach the listener. Responses and chunks keep the `providerId` of the provider
that served them.

## Provider mapping

| | HTTP providers | Apple Foundation Models | Gemini Nano |
| --- | --- | --- | --- |
| `schema` | sent in the API's own format | sent to the native bridge | written into the prompt |
| `instructions`, system messages | yes | session instructions | written into the prompt |
| conversation, tools | yes | no; `withEmulatedTools()` adds both | no; `withEmulatedTools()` adds both |
| images | yes | no | no |
| temperature | yes, except Anthropic | yes | yes |
| output limit | yes | yes | yes |
| stop sequences | yes, except the OpenAI Responses API | no | no |
| seed | OpenAI chat completions and Gemini | no | yes |

HTTP providers are `OpenAiCompatibleProvider`, `OpenAiResponsesProvider`,
`AnthropicProvider` and `GeminiProvider`. Each provider reports the matching
capabilities, so this table is also what a router sees.

The metadata keys that carried a schema or a system prompt before `0.3.0`
(`seisei.openai.responseSchema`, `seisei.openai.systemPrompt`,
`seisei.apple.schemaPath`) are gone.
