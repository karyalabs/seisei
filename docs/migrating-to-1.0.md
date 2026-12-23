# Migrating to 1.0

This guide covers two starting points:

- [From 0.1.0-dev.2](#from-010-dev2), the last version of `seisei` on
  pub.dev. Read this section and then the next one.
- [From 0.3.0-dev](#from-030-dev), if you depend on the repository through
  git.

The 1.0 API is on the `rebuild` branch as `0.3.0-dev.0` and has no pub.dev
release yet. It needs Dart 3.14 and Flutter 3.50.
[Install from git](../README.md#install-from-git) has a `pubspec.yaml` to copy.

## From 0.1.0-dev.2

### Packages and imports

Every package now shares one version.

| Old package | Now |
| --- | --- |
| `seisei_schema` | `package:seisei/seisei.dart` |
| `seisei_router` | `package:seisei/seisei.dart` |
| `seisei_flutter_intents` | `seisei_intents_flutter`, with the contracts in `seisei_intents` |
| `seisei_apple` | `seisei_apple` (pure Dart) and `seisei_apple_flutter` (the plugin and `MethodChannelAppleFoundationModelsBackend`) |
| `seisei_ui`, `seisei_tagflow` (`SeiseiBlock`, `SeiseiTagflowAdapter`) | `seisei_tagflow` (`TagflowOutput`, `markdownDocument()`) and `tagflow_flutter` to render. A new API, not a rename |
| `seisei_flutter` on `main` (`SeiseiNativeBlocks`), never published | `seisei_tagflow`. Its [README](../packages/discontinued/seisei_flutter/README.md) maps each class |

Native hosts for App Intents import the Swift module `seisei_intents_flutter`
instead of `seisei_flutter_intents`. The Swift class names and all channel
names are the same.

### Requests

A request carries its own schema now, and the provider checks the reply
before your decoder runs.

```dart
// Before
final response = await client.generate(
  GenerationRequest<Draft>(
    prompt: 'Draft a post.',
    decode: (raw) => draftSchema.decode(raw, Draft.fromJson),
    metadata: {
      AppleFoundationModelsProvider.schemaPathMetadataKey: schemaFile.path,
    },
  ),
);

// After
final response = await client.generateStructured(
  prompt: 'Draft a post.',
  schema: draftSchema,
  fromJson: Draft.fromJson,
);
```

Text needs no decoder:

```dart
// Before
final response = await client.generate(
  GenerationRequest<String>(
    prompt: 'Name a colour.',
    decode: (raw) => raw! as String,
  ),
);

// After
final response = await client.generateText('Name a colour.');
```

| Old | New |
| --- | --- |
| `GenerationRequest.prompt` as the whole input | `messages`; `prompt:` still builds a single turn, and `prompt` returns the last user message |
| `capabilities` default `{structuredGeneration}` | empty; `requiredCapabilities` adds what the request needs |
| `metadata['seisei.apple.schemaPath']` | `schema` |

### Schemas

`ObjectSchema` comes from the shared `kiso` package, which
`package:seisei/seisei.dart` re-exports.

```dart
// Before
const draftSchema = ObjectSchema(
  name: 'Draft',
  requiredStringFields: {'title'},
  fields: {
    'count': ObjectField.integer(minimum: 0),
    'tags': ObjectField.string(isArray: true, isRequired: false, maxItems: 3),
  },
);

// After
const draftSchema = ObjectSchema(
  name: 'Draft',
  required: {
    'title': StringSchema(),
    'count': IntegerSchema(minimum: 0),
  },
  optional: {'tags': ListSchema(StringSchema(), maxItems: 3)},
);
```

| Old | New |
| --- | --- |
| `requiredStringFields`, `fields`, `isRequired` | the `required` and `optional` maps |
| `ObjectField.string(enumValues:, pattern:)` | `StringSchema(oneOf:, pattern:)` |
| `ObjectField.integer`, `.number`, `.boolean`, `.nullValue` | `IntegerSchema`, `NumberSchema`, `BooleanSchema`, `NullSchema` |
| `isArray: true`, `minItems`, `maxItems` | `ListSchema(items, minItems:, maxItems:)` |
| `ObjectField.object(schema: s)` | `s` |
| `ObjectField.union(variants:)` | `AnyOfSchema([...])`, or `schema.nullable()` for a union with null |
| `ObjectField.discriminatedUnion(discriminatorKey:, variants:)` | `TaggedSchema(tag, {...})` |
| `SeiseiSchema`, `ObjectFieldType` | `Schema`, a sealed class |
| `SchemaValidationError`, path `$.author.name` | `SchemaError`, JSON Pointer path `/author/name` |
| `schema.decode(value, fromJson)` | `schema.decodeOutput(value, fromJson)` |

Behaviour that changed:

- An object with a field the schema does not list is rejected. Pass
  `allowUnknown: true` to accept it.
- A `null` for an optional field reads as absent: your decoder finds no such
  key.

### Tools

`ToolDefinition` and `ToolCall` are still there for providers. In an app,
declare typed `Tool`s and let `SeiseiClient.run` do the loop. If you have a
`parameters` map of raw JSON Schema, keep it with `Tool.json`, whose handler gets
the arguments unchecked. See [specs/runs.md](specs/runs.md).

### Streaming

| Old | New |
| --- | --- |
| `GenerationChunk.structuredPatches` | `GenerationChunk.outputOps` |
| `StructuredPatch(operation:, path: ['tags', 0])` | `ValueOp`, with a JSON Pointer path (`/tags/0`) |
| `diffStructuredValues(a, b)` | `diffJson(a, b)`; `applyValueOps` applies the result |

### Routing

`SeiseiRouter` is a `SeiseiProvider`, so it goes into a `SeiseiClient` and
also streams:

```dart
// Before
final response = await SeiseiRouter([apple, cloud]).generate(request);

// After
final client = SeiseiClient(
  provider: SeiseiRouter([apple, cloud], allowCloudFallback: true),
);
final response = await client.generate(request);
```

An `onDevicePreferred` request, the default, no longer reaches a cloud
provider unless you set `allowCloudFallback: true`. A cloud provider used
without a router accepts only `PrivacyPolicy.cloudAllowed`.

### Errors

| Old | New |
| --- | --- |
| `DecodeException` from model output | `SeiseiException` with `decodeFailed` |
| `DecodeException` | kiso's type of the same name, thrown only for malformed wire data and saved logs |
| `SeiseiErrorCode.toolRejected` | gone; a denied call goes back to the model as an error result |
| `const PrivacyPolicyRejectedException(...)` | the same without `const` |

Look for `on DecodeException` in your code. It still compiles, but it no longer
catches a bad reply:

```dart
// Before
} on DecodeException catch (error) {

// After
} on SeiseiException catch (error) {
  if (error.code == SeiseiErrorCode.decodeFailed) {
```

There are many more codes. See [Error codes](#error-codes).

### Apple Foundation Models

| Old | New |
| --- | --- |
| `import 'package:seisei_apple/seisei_apple.dart'` for the plugin backend | also `package:seisei_apple_flutter/seisei_apple_flutter.dart` |
| `AppleFoundationModelsProvider(backend:, mode:)` | `AppleFoundationModelsProvider(backend:)` |
| `AppleFoundationModelsMode.pcc` | gone; there is no public API for it |
| `AppleFoundationModelsAvailability.pccAvailable` | gone |
| provider id `apple_system` | `apple_foundation_models` |
| `FoundationModelsSchemaEncoder.metadataForFile` | gone; set `GenerationRequest.schema` |
| `PlatformException` from a native failure | `SeiseiException` with a typed code |

A custom `AppleFoundationModelsBackend` also needs `closeSession`; an empty
method is fine without sessions. Its `stream` ends with an
`AppleFoundationModelsDone(value)`.

A schema the framework cannot express fails with `unsupportedCapability`. With
`maxOutputTokens` set, `finishReason` is `null`, because the framework does not
say whether it stopped at the limit.

### App actions

| Old | New |
| --- | --- |
| `SeiseiFlutterIntentsRuntime` | `MethodChannelAppActionBridge` in `seisei_intents_flutter` |
| `action.toToolDefinition()` and calling `invoke` yourself | `await bridge.tools()`, passed to `client.run` |

The Swift generator changed too:

| Old | New |
| --- | --- |
| `sourceForAction(action, shortcut: s)` | `sourceForShortcuts({'CreateNoteIntent': s})`, keyed by the intent's Swift type, since an app can have only one shortcuts provider |
| `writeSources` writes one file per action | also `SeiseiAppShortcuts.swift` when there are shortcuts; add it to the target |

Only actions the system may show get Swift code: a `toolOnly` action, which is
the default of `AppActionDefinition.fromTool`, is rejected.

`AppActionDefinition` has an `effect`. An action without one counts as
`write`, so a run asks before calling it.

## From 0.3.0-dev

### Running tools

`runTools` is replaced by `run`, which returns a `Run` you can watch, approve
and cancel.

```dart
// Before
final response = await client.runTools(
  request.copyWith(tools: [weatherDefinition]),
  handlers: {'weather': (call) => weatherFor(call.arguments['city']! as String)},
  approve: (call) async => await confirm(call),
);

// After
final run = client.run(
  request,
  tools: [
    Tool<String, String>(
      name: 'weather',
      description: 'Current weather in a city.',
      input: const ObjectSchema(required: {'city': StringSchema()}),
      decode: (json) => json['city']! as String,
      effect: Effect.read,
      handler: weatherFor,
    ),
  ],
  // `approve` was asked about every tool. By default a run asks only before
  // tools that write or leave the device.
  approval: ApprovalPolicy.askFor(Effect.values.toSet()),
);
await for (final event in run.events) {
  if (event case ApprovalNeeded(:final call)) {
    run.decide(
      call.id,
      await confirm(call)
          ? const ApprovalDecision.approve()
          : const ApprovalDecision.deny(),
    );
  }
}
final answer = await run.result;
```

Leave out `approval:` if reads need no question. A denied call no longer throws:
the model is told and carries on, so the run still ends with an answer. Call
`run.cancel()` to stop instead.

| Old | New |
| --- | --- |
| `SeiseiClient.runTools`, `ToolHandler` | `SeiseiClient.run` with typed `Tool`s |
| `ToolApproval` | `ApprovalPolicy` by effect, and `Run.decide` |
| `ToolRejectedException`, `SeiseiErrorCode.toolRejected` | gone; the model gets an error result |
| `Decision` | `ApprovalDecision` |
| `approve:` on `run`, `Run` and `Conversation` | `approval:` |
| `AppActionBridge.toolDefinitions()`, `toolHandlers()` | `tools()` |
| app action tool named `notes.create` | `notes_create`; saved run logs keep the old name |

Tool names must be 1 to 64 letters, digits, `_` or `-`. `Tool` throws an
`ArgumentError` for any other name.

`run.decide` returns whether the call was still waiting instead of throwing a
`StateError`, since a run can be cancelled while the user decides.
`run.pendingApprovals` is the list of waiting `ToolCall`s, not their ids, and a
call with invalid arguments goes back to the model without asking. That includes
arguments that are not JSON, which used to fail with `decodeFailed`: the call now
has an `argumentsError`. If you run `response.toolCalls` yourself, skip those. A
request
passed to `run` may not declare `tools` of its own; pass `Tool`s with handlers,
to `run` or to `Conversation.sendRequest`.

`run.cancel()` now ends the run at once, even while a tool handler is still
busy. The handler itself keeps going, so stop long work yourself if it matters.

`seisei_kata` needs a kata with `KataIntent.schemas`. The code that calls
`session.tools()` stays the same, but what the model sends and gets back
changed, which matters for scripted replies and saved run logs:

| `kata_apply` | Old | New |
| --- | --- | --- |
| input | `intent`, one open object | `intents`, a list with exact fields per type |
| `selection.update` | `values` maps IDs to flags | `values` lists `{id, selected}` |
| `stale` result | `grants`, every grant | `grant`, the one asked for |

### Schemas and streaming

If you still use `ObjectField` or `StructuredPatch`, follow
[Schemas](#schemas) and [Streaming](#streaming) above. Classes from
`seisei_generator` need a new `build_runner` run, and the schema is `final`
now:

```dart
// Before
static const ObjectSchema schema = _$DraftSchema;

// After
static final ObjectSchema schema = _$DraftSchema;
```

A schema that refers to itself through another class is now a build error
instead of a stack overflow in the app.

### Gemini Nano backends

A custom `GeminiNanoBackend` returns `GeminiNanoReply`s from `generate` and
`stream` instead of strings. `JsonStructuredOutput.parse` is `extractObject`.

### Error codes

`providerUnavailable` used to cover most failures. It now means only that the
model is not ready or its service is failing.

| What happened | Code before | Code now |
| --- | --- | --- |
| No connection, server not running, stream lost halfway | `providerUnavailable` | `network` |
| Unknown model, bad option, any other rejected request | `providerUnavailable` | `invalidRequest` |
| Prompt longer than the context window | `providerUnavailable` | `contextLengthExceeded` |
| A run failed with an error that is not a `SeiseiException` | `providerUnavailable` | `unknown` |
| Gemini Nano is busy | `providerUnavailable` | `rateLimited` |
| Gemini Nano battery quota, OpenAI credit, ChatGPT plan share used up | `providerUnavailable` or `rateLimited` | `rateLimited` with `isQuota` |
| No API key for Anthropic or Gemini | `providerUnavailable` | `unauthorized` |
| A content filter left no text | an empty answer | `refused` |
| Output limit reached before any text, or while calling tools | an empty answer, or a call with missing arguments | `truncated` |

An exhaustive `switch` over `SeiseiErrorCode` needs the new cases. If you only
want to know whether to offer "Try again", use `isRetryable`:

```dart
// Before
final canRetry = switch (error.code) {
  SeiseiErrorCode.rateLimited ||
  SeiseiErrorCode.timeout ||
  SeiseiErrorCode.providerUnavailable => true,
  _ => false,
};

// After
final canRetry = error.isRetryable;
```

### Retries

| Old | New |
| --- | --- |
| `OpenAiRetryPolicy`, `AnthropicRetryPolicy`, `GeminiRetryPolicy` | `RetryPolicy` |
| exact backoff | up to 20 percent shorter at random; pass `jitter: 0` for the old timing |
| `Retry-After` read on a rate limit only | on every error that is retried |
| HTTP providers decide by status | every provider decides by `SeiseiErrorCode`, so `retryOn` applies |

### Provider options

| Old | New |
| --- | --- |
| `OpenAiCompatibleProvider.requestMetadata(requestOptions: o)` | `{OpenAiCompatibleProvider.requestOptionsMetadataKey: o}` |
| `requestMetadata(responseSchema:, systemPrompt:)` and their metadata keys | `GenerationRequest.schema`, `instructions` |
| `metadata[OpenAiCompatibleProvider.toolCallsMetadataKey]` | `GenerationResponse.toolCalls` |
| `AppleFoundationModelsProvider(mode:)`, `schemaPathMetadataKey` | gone; see [Apple Foundation Models](#apple-foundation-models) |
| provider id `apple_system` in logs, usage totals and routing | `apple_foundation_models`, or pass `id:` |

`OpenAiCompatibleProvider` sends `max_completion_tokens` instead of
`max_tokens` to `api.openai.com` and to Azure's `/openai/v1` endpoint. Other
servers, Azure deployment URLs included, still get `max_tokens`. A reasoning
model behind such a URL needs `outputLimitField: 'max_completion_tokens'`.

For ChatGPT accounts, `ChatGptAuthErrorCode.network` also covers OpenAI being
busy or failing, and `models()` reports a request that keeps failing with 401
as `rejected` instead of `signedOut`. The plan does not accept a temperature or an output
limit, so the provider leaves both out.

### Privacy in conversations

A `Conversation` sends its turns with its own `privacyPolicy`, which is
`onDevicePreferred` unless you say otherwise. For a cloud provider without a
router, set it once:

```dart
final chat = Conversation(client, privacyPolicy: PrivacyPolicy.cloudAllowed);
```

### Retrying a chat turn

`Conversation.retry()` on a finished turn keeps the old answer until the new
one arrives, and puts it back when the run fails. `failed` stays `null` then.

Starting a turn after `Conversation.close()` throws a `StateError`.

### Writing a provider

`GenerationAbort` is no longer in `seisei.dart`:

```dart
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
```

The same library has the request check, reply decoding and streaming parts
that providers used to copy. End with `request.buildResponse(...)`, which also
refuses tool calls from a reply that was cut off. When a reply calls tools and
the request has a schema, `hasValue` is `false` and any text beside the calls is
not decoded.

`ModelCapability` is an extension type now, so a `const` set of capabilities
works. HTTP providers can build on
[`seisei_http`](../packages/seisei_http/README.md).

### Tests

`FakeProvider` and `ScriptedProvider` check a scripted value against the
request's `schema`. A test whose fake reply does not match now fails with
`decodeFailed`; fix the reply, or drop the schema from the request.

They also refuse what a real provider refuses. `ScriptedProvider` is an on-device
model by default. When you pass `capabilities`, include
`ModelCapability.onDeviceInference`, or the fake counts as a cloud provider and
needs a request with `PrivacyPolicy.cloudAllowed`. `FakeProvider.stream` needs
`ModelCapability.streaming`.
