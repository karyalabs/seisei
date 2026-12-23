# Emulated tools for structured-output models

Status: implemented on the `rebuild` branch.

## Why

On-device models are first class, but Apple Foundation Models and Gemini
Nano have structured output and no tool calling in Seisei, and usually no
multi-turn conversations either. A `client.run(request, tools: [...])` on
them failed with `unsupportedCapability`, so an app had to choose between
tools and on-device inference.

## Shape

`EmulatedTools(inner)`, or `inner.withEmulatedTools()`, is a
`SeiseiProvider` decorator in `seisei` (pure Dart).

- `availability()` reports `inner`'s capabilities plus `multiTurn`, and
  plus `toolCalling` when `inner` has `structuredGeneration`. `id` is
  `inner.id`.
- A request with tools, on an `inner` without `toolCalling`, becomes one
  structured generation. Its schema is

  ```text
  ToolStep { step: tagged on "action" {
    <tool name>: Call   { arguments: <the tool's input> }  // omitted when empty
    answer:      Final  { answer: <request schema, or a string> }
  } }
  ```

  A tool step comes back as `GenerationResponse.toolCalls` with one call
  (with a random id, so ids stay unique when old messages are left out), so
  `Run` works unchanged. An answer is decoded with the request's own decoder; a
  text answer is also streamed as one `delta` chunk.
- Instructions are the request's, then a short tool-choice paragraph and
  one line per tool (`- name: description`). Small models follow short
  instructions better, so that is all.
- When `inner` lacks `multiTurn`, the conversation is written as one user
  message (`EmulatedTools.flattenConversation`): `User:`, `Assistant:`,
  `Assistant called <tool> <json args>`, `<tool> returned|failed: <result>`,
  then "Choose the next step." System messages stay system messages. A
  multi-turn `inner` keeps the turns, with tool calls and results as text.
  Multi-turn requests without tools are flattened the same way. The images of
  every turn go on that message, marked `[image 1]` and so on where they were.
- Requests go to `inner` unchanged when it has `toolCalling`, or when the
  request has no tools and is single-turn (or `inner` has `multiTurn`).
- Streaming uses `inner.stream` when it reports `streaming`, and emits one
  final chunk; partial step snapshots are not forwarded.
- A router reports what any one of its providers can do, so wrapping it would
  skip emulation. `router.withEmulatedTools()` wraps its providers instead.

## Tool arguments

`ToolDefinition.input` now carries the typed tool's `ObjectSchema`, and the step
uses it, named `<tool>_args` when it has no name. A `Tool.json` tool's JSON
Schema is converted when it stays in the common subset (objects with
`properties` and `required`, `string` with `enum` or `pattern`, `integer`,
`number` with bounds, `boolean`, `array` with `items`); nested objects are named
after their path. Otherwise, as for objects that take fields they do not name
(`additionalProperties`), the model writes the arguments as a JSON string,
described with the raw schema. An empty schema means no arguments.

A call that does not match, or names no tool, comes back with
`ToolCall.argumentsError`. A run tells the model what was wrong and nobody is
asked to approve it, as on any provider.

## Constraints

- The schema names every nested object and uses no `Schema.json`, so
  `FoundationModelsSchemaEncoder` accepts it (tested in `seisei_apple`).
  The Apple encoder names unnamed objects inside a tool's own input itself.
- A tool may not be named `answer`; such a request fails with
  `unsupportedCapability`.
- One tool call per step.
