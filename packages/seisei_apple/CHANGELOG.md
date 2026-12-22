## Unreleased

- **Breaking:** `AppleFoundationModelsBackend.stream` ends with an
  `AppleFoundationModelsDone` instead of a `{'done': true, 'value': ...}` map,
  so a structured reply with its own `done` field no longer ends the stream
  early. The last chunk's `rawValue` is the reply itself.
- `availability()` reports unavailable instead of throwing where there is no
  plugin or `fm` CLI, which crashed a router on other platforms.
- The provider knows the iOS 27 error names: `contextSizeExceeded` is
  `contextLengthExceeded` and a native timeout is `timeout`.
- **Breaking:** a schema the model cannot generate fails with
  `unsupportedCapability` instead of an `ArgumentError`. Nested objects no
  longer need a `name`; one without is named after its path.
- **Breaking:** `finishReason` is `null` when the request sets
  `maxOutputTokens`, because Foundation Models does not report a cut-off
  reply. A temperature above 1 is sent as 1.
- Structured output works through `FmCliBackend`, which prints JSON as text.
- A session opened after a hot restart no longer continues the transcript of
  one from before it, and a request that was starting while its session closed
  fails with `StateError` instead of opening the native session again.
- **Breaking:** `AppleFoundationModelsMode` and `mode:` are gone; there is one
  model, the on-device one. The provider id is now `apple_foundation_models`
  instead of `apple_system`, and can be set with `id:`.
- **Breaking:** the deprecated `schemaPathMetadataKey`,
  `FoundationModelsSchemaEncoder.metadataForFile` and
  `AppleFoundationModelsRequest.schemaPath` are gone. Set
  `GenerationRequest.schema`.
- **Breaking:** a request larger than the model's context window fails with
  `contextLengthExceeded` instead of `providerUnavailable`.
- Runs with tools work through `provider.withEmulatedTools()` from
  `seisei`; the tool step schema encodes for Foundation Models.
- **Breaking:** `FoundationModelsSchemaEncoder` encodes kiso
  `ObjectSchema`s: `anyOf` and `nullable()` unions, tagged unions (the tag
  comes first in `required` and `x-order`) and lists of any shape.
  Properties keep their declared order, required fields first, instead of
  being sorted, and `Schema.json` is rejected.
- **Breaking:** invalid replies and decoder failures throw `SeiseiException`
  with `decodeFailed`, and streamed chunks carry `outputOps` instead of
  `structuredPatches`.
- **Breaking:** the Dart SDK lower bound is now `3.14.0`, the floor of the
  shared `kiso` package.

## 0.3.0-dev.0

`0.2.0-dev.0` was never published, so this is the first release with the
changes listed under it too.

- Raise the Flutter lower bound to `3.35.0`, the oldest release that ships
  the Dart `3.9` the package needs; CI now tests that minimum.
  ([#34](https://github.com/karyalabs/seisei/issues/34))
- **Breaking:** this package is pure Dart. The Flutter plugin, its Swift
  sources and `MethodChannelAppleFoundationModelsBackend` move to the new
  `seisei_apple_flutter` package; add it and import
  `package:seisei_apple_flutter/seisei_apple_flutter.dart`. Channel names are
  unchanged.
- Add `AppleFoundationModelsBackendException`, which native backends throw
  in place of Flutter's `PlatformException`; the provider maps it onto
  `SeiseiException` codes as before.
- `MethodChannelAppleFoundationModelsBackend` fails a stream with a
  `DecodeException` when the plugin sends an unknown event type, instead of
  ignoring the event and leaving the stream open.
- **Breaking:** remove `AppleFoundationModelsMode.pcc` and
  `AppleFoundationModelsAvailability.pccAvailable`. The native bridge cannot
  reach Private Cloud Compute through a public FoundationModels API, so the
  option is gone until it can. ([#31](https://github.com/karyalabs/seisei/issues/31))
- **Breaking:** `AppleFoundationModelsBackend` gains `closeSession`, and
  `AppleFoundationModelsRequest` gains `schema` and `sessionId`. Custom
  backends need a `closeSession` (a no-op is fine).
- Pass the schema to the native bridge with the request instead of through a
  temporary file. `FmCliBackend` writes the file `fm --schema` needs itself.
- Run several streams at once: streams share one event channel and carry a
  request id, and cancelling one stops only its native task.
- Add opt-in multi-turn sessions with
  `AppleFoundationModelsProvider.openSession()`.
- Share one Swift source between iOS and macOS (`darwin/`, with
  `sharedDarwinSource`), and add Swift tests for the bridge logic.

- Honour `GenerationRequest.schema`: the provider writes the
  FoundationModels schema file, deletes it afterwards, and validates the
  reply against the schema before decoding.
  ([#23](https://github.com/karyalabs/seisei/issues/23))
- Send `instructions`, system messages, `temperature` and the output limit
  to the session (the native bridge maps them to `LanguageModelSession`
  instructions and `GenerationOptions`). Multi-turn conversations, stop
  sequences, seeds and tools are not supported and are rejected as
  unsupported capabilities. ([#24](https://github.com/karyalabs/seisei/issues/24))
- Deprecate `AppleFoundationModelsProvider.schemaPathMetadataKey` and
  `FoundationModelsSchemaEncoder.metadataForFile`. They still work in this
  release and are removed in `0.4.0`.
- Map native failures to typed errors ([#27](https://github.com/karyalabs/seisei/issues/27)): guardrail
  violations and refusals are `refused`, rate limits and concurrent request
  limits are `rateLimited`, decoding failures are `decodeFailed`, and
  everything else is `providerUnavailable`, instead of raw
  `PlatformException`s. The native plugin now sends a specific error code.
- Honour `GenerationRequest.timeout` and `cancellation`
  ([#28](https://github.com/karyalabs/seisei/issues/28)). The method channel backend asks the native plugin to
  cancel the `respond` task, a cancelled stream stops the native task, and
  the `fm` CLI backend kills a streaming process.
  `AppleFoundationModelsRequest.abortTrigger` carries the signal to custom
  backends.

## 0.2.0-dev.0

- Depend on `seisei` only; schema types now come from `package:seisei`.
- Move to the shared Seisei package version.

## 0.1.0-dev.10

- Encode explicit `ObjectField.nullValue` union variants as FoundationModels
  `anyOf` branches and verify them in the local AFM smoke.

## 0.1.0-dev.9

- Encode `ObjectField.discriminatedUnion` schemas as tagged FoundationModels
  `anyOf` object variants.

## 0.1.0-dev.8

- Emit `GenerationChunk.structuredPatches` for schema-backed structured
  streaming snapshots.

## 0.1.0-dev.7

- Decode safe schema-backed streaming snapshots into
  `GenerationChunk.partialValue` while preserving raw snapshots and terminal
  values.

## 0.1.0-dev.6

- Encode verified field-level union schemas from `seisei_schema` into
  FoundationModels `anyOf` JSON.

## 0.1.0-dev.5

- Encode nested object schemas, string enum choices, numeric ranges, string
  patterns, and array size constraints into FoundationModels schema JSON.
- Improve PCC availability diagnostics for context-sensitive `fm` CLI behavior.

## 0.1.0-dev.4

- Map typed `seisei_schema` object fields into FoundationModels schema JSON
  and verify typed schema generation in the local AFM smoke.

## 0.1.0-dev.3

- Add streaming generation support for the system Apple model through
  `AppleFoundationModelsBackend.stream`, `AppleFoundationModelsProvider.stream`,
  the local `fm` CLI backend, and native iOS/macOS Flutter event channels.

## 0.1.0-dev.2

- Add `FoundationModelsSchemaEncoder` for mapping the current
  `seisei_schema` `ObjectSchema` contract into FoundationModels
  `GenerationSchema` JSON files and provider metadata.

## 0.1.0-dev.1

- Add native iOS/macOS schema-backed generation for provider-specific
  FoundationModels `GenerationSchema` JSON files passed through `schemaPath`.

## 0.1.0-dev.0

- Add Apple Foundation Models backend abstraction and `fm` CLI backend boundary.
