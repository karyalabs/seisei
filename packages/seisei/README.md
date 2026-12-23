# seisei

Typed AI for Dart and Flutter: ask any model for text or for one of your own
Dart types. This package holds the client, requests, schemas, tools,
conversations, routing and retries. The models live in provider packages.

## Getting started

[Add `seisei` and `seisei_openai` from git](../../README.md#install-from-git).
This example runs against [Ollama](https://ollama.com) on your machine, so it
needs no API key (`ollama pull llama3.2` first):

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';

final client = SeiseiClient(
  provider: OpenAiCompatibleProvider(
    model: 'llama3.2',
    baseUrl: Uri.parse('http://localhost:11434/v1'),
    runsOnDevice: true,
  ),
);

Future<void> main() async {
  final reply = await client.generateText(
    'Write a haiku about typed data.',
    instructions: 'Reply with the poem only.',
  );
  print(reply.value);
}
```

Swap the provider for Apple Foundation Models, Gemini Nano, OpenAI, Anthropic
or Gemini and the rest stays the same. The
[repository README](../../README.md#packages) lists them all.

Requests stay on the device by default. A cloud provider refuses a request
until you allow it, with `privacyPolicy: PrivacyPolicy.cloudAllowed` on the
request or a [router](#routing-and-privacy) with `allowCloudFallback: true`.

## Structured output

Give the request a schema and a `fromJson`, and get your own type back:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';

final class City {
  const City(this.name, this.country);

  factory City.fromJson(Map<String, Object?> json) =>
      City(json['name']! as String, json['country']! as String);

  static const schema = ObjectSchema(
    name: 'City',
    required: {'name': StringSchema(), 'country': StringSchema()},
  );

  final String name;
  final String country;
}

Future<City> largestCity(SeiseiClient client) async {
  final reply = await client.generateStructured(
    prompt: 'Name the largest city in Japan.',
    schema: City.schema,
    fromJson: City.fromJson,
  );
  return reply.value;
}
```

The reply is checked against the schema before `fromJson` runs, so a malformed
answer is a `SeiseiException` (`decodeFailed`), never a bad object.
A code fence or a sentence around the JSON object does no harm.
`seisei_generator` can write the schema and `fromJson` for you.

### Schemas

Schemas come from the shared [`kiso`](https://github.com/karyalabs/kiso)
package, and `package:seisei/seisei.dart` re-exports them. An `ObjectSchema`
validates JSON-compatible model output before application code decodes it
into typed Dart values: strings with enums and patterns, integers and
numbers with ranges, booleans, lists with size limits, nested objects,
`anyOf` unions, `nullable()` values and tagged unions. Objects reject
fields they do not list, and every failure has a stable code and a JSON
Pointer (`/author/name: string.pattern`).

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';

final schema = ObjectSchema(
  name: 'Draft',
  required: {
    'title': const StringSchema(),
    'author': const ObjectSchema(
      name: 'Author',
      required: {'name': StringSchema(pattern: r'^[A-Z][a-z]+$')},
    ),
    'status': const StringSchema(oneOf: ['draft', 'published']),
    'count': const IntegerSchema(minimum: 0, maximum: 10),
    'message': Schema.tagged('kind', const {
      'note': ObjectSchema(required: {'text': StringSchema()}),
    }),
  },
  optional: {
    'contact': const StringSchema().nullable(),
    'tags': const ListSchema(StringSchema(), minItems: 1, maxItems: 3),
  },
);

String titleOf(Object? rawJson) =>
    schema.decodeOutput(rawJson, (json) => json['title']! as String);
```

`decodeOutput` (and `checkOutput`) throw a `SeiseiException` with
`decodeFailed` that lists every `SchemaError`. Use kiso's `schema.check`
instead for payloads from a caller, which throws a `DecodeException`.
`toJsonSchema()` exports a schema as JSON Schema; providers that need their
own flavour (OpenAI strict mode, Anthropic, Apple Foundation Models) encode
it themselves.

To derive the schema and decoder from an annotated class instead, use
`@GenerateSchema()` with the `seisei_generator` package:

```dart
@GenerateSchema()
class Draft {
  const Draft({required this.title, this.tags});

  factory Draft.fromJson(Map<String, Object?> json) => _$DraftFromJson(json);

  static final ObjectSchema schema = _$DraftSchema;

  /// Headline shown above the article.
  final String title;

  @SchemaField(maxItems: 3)
  final List<String>? tags;
}

final draft = Draft.schema.decodeOutput(rawJson, Draft.fromJson);
```

A `description` on any schema is guidance for the model. Validation ignores
it. A `null` for an optional field that is not nullable counts as absent,
because models often write `null` for a field they leave out.

## Requests

`generateText` and `generateStructured` cover the common cases. Build a
`GenerationRequest` when you need more, such as a timeout, or to stream:

```dart
final request = GenerationRequest.text(
  'Summarise this note: $note',
  options: const GenerationOptions(temperature: 0.2, maxOutputTokens: 200),
  timeout: const Duration(seconds: 20),
);

await for (final chunk in client.stream(request)) {
  if (chunk.delta case final delta?) stdout.write(delta);
}
```

- `GenerationRequest.structured` is the same for a schema, and
  `GenerationRequest.conversation(messages: [...])` takes several turns.
- `requiredCapabilities` lists what a provider needs to serve the request. A
  provider that lacks one fails with `unsupportedCapability` instead of
  ignoring part of the request. Temperature and the output limit are hints.
- Replies and final chunks carry a `finishReason` and, where the provider
  reports it, token `usage`.

### Streaming

- `GenerationChunk.delta` is the text added.
- `GenerationChunk.partialValue` is your type decoded from the reply so far. It
  stays `null` until your `fromJson` can read it, which is usually when the last
  required field has arrived.
- `GenerationChunk.outputOps` are the changes to a structured reply since the
  last chunk: RFC 6902 `add`, `replace` and `remove` with JSON Pointer paths.
  `applyValueOps` applies them.
- `GenerationChunk.value` is the final value, on the chunk with `isDone`.

To show a form or card while it fills in, apply the ops instead of waiting for
`partialValue`:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';

Stream<Object?> preview(
  SeiseiClient client,
  GenerationRequest<Object?> request,
) async* {
  Object? draft = const <String, Object?>{};
  await for (final chunk in client.stream(request)) {
    draft = applyValueOps(draft, chunk.outputOps).value;
    yield draft; // {}, {title: A day}, {title: A day hike, stops: []}, ...
  }
}
```

### Images

Pass `images` to ask about a photo, a receipt or a screenshot. A
`GenerationImage` comes from encoded bytes (PNG, JPEG, WebP or GIF) or an
`https` URL the provider fetches. Anything else, such as a HEIC photo, throws an
`ArgumentError` when you create it:

```dart
final receipt = await client.generateStructured(
  prompt: 'Read the merchant and the total.',
  images: [GenerationImage.bytes(await photo.readAsBytes())],
  schema: Receipt.schema,
  fromJson: Receipt.fromJson,
  privacyPolicy: PrivacyPolicy.cloudAllowed,
);
```

The OpenAI, Anthropic and Gemini providers accept images. The on-device Apple
and Gemini Nano providers do not yet, so a router skips them.

## Errors

Every provider fails with a `SeiseiException`. Its `code` says what went wrong
and `isRetryable` whether the same request may work later:

| Code | Meaning | What to do |
| --- | --- | --- |
| `network` | no connection, or it was lost | offer to try again |
| `timeout` | too slow, or past the request's `timeout` | offer to try again |
| `rateLimited` | too many requests; `retryAfter` may say how long to wait | wait, then try again |
| `rateLimited` with `isQuota` | a plan, credit or daily allowance is used up | tell the user, or use another provider |
| `providerUnavailable` | the model is not downloaded or ready, or its service is failing | try again later, or use another provider |
| `unauthorized` | the key or token is missing, wrong or not allowed | ask for the key, or sign in again |
| `contextLengthExceeded` | the input is too long for the model | send less |
| `invalidRequest` | the provider rejected the request | fix the model name or options |
| `unsupportedCapability` | the provider cannot do what the request needs | use another provider |
| `privacyPolicyRejected` | the request may not leave the device | allow it, or use an on-device provider |
| `refused` | the model or its safety system said no, or a content filter left no text | change the request |
| `truncated` | the reply hit the output limit | raise `maxOutputTokens` |
| `decodeFailed` | the reply did not match the schema | ask again, or simplify the schema |
| `toolStepLimitExceeded` | a run kept calling tools until `maxSteps` | raise `maxSteps`, or narrow the task |
| `cancelled` | your `CancellationToken` fired | nothing |
| `unknown` | an unexplained failure, such as a bug in a provider | read `source` |

`message` is written for developers. Log it, and show your own words:

```dart
try {
  show((await client.generate(request)).value);
} on SeiseiException catch (error) {
  log('$error');
  showError(
    switch (error.code) {
      .network => 'You seem to be offline.',
      .unauthorized => 'Check your API key.',
      .refused => 'The model will not answer this.',
      _ => 'Something went wrong.',
    },
    canRetry: error.isRetryable,
  );
}
```

Cancel a request with a `CancellationToken`, for example when the user leaves
the screen:

```dart
final token = CancellationToken();
final request = GenerationRequest.text(prompt, cancellation: token);
// Later:
token.cancel();
```

## Runs and tools

A run is one task with tools, from the first request to the final answer. You
can watch it, approve its tool calls, cancel it and save it.

Each tool declares an `Effect`: `read`, `write` or `external`. By default a
run calls `read` tools and asks before anything that writes or leaves the
device.

```dart
final weather = Tool<String, String>(
  name: 'weather',
  description: 'Current weather in a city.',
  input: const ObjectSchema(required: {'city': StringSchema()}),
  decode: (json) => json['city']! as String,
  effect: Effect.read,
  handler: weatherFor,
);

final run = client.run(
  GenerationRequest.text('What is the weather in Pune?'),
  tools: [weather],
  maxSteps: 4,
);

await for (final event in run.events) {
  switch (event) {
    case TextDelta(:final text):
      stdout.write(text);
    case ApprovalNeeded(:final call):
      final approved = await confirm('Allow ${call.name}?');
      run.decide(
        call.id,
        approved
            ? const ApprovalDecision.approve()
            : const ApprovalDecision.deny(),
      );
    case RunFailed(:final code, :final isRetryable):
      showError(code, canRetry: isRetryable);
    default:
  }
}
final answer = await run.result;
```

- Tool names are 1 to 64 letters, digits, `_` or `-`.
- Invalid arguments, a handler that throws and a denied call go back to the
  model as error results, so it can recover. Arguments are checked before you
  are asked to approve the call.
- `run.pendingApprovals` lists the calls still waiting, for a screen that opens
  late.
- `RunFailed` carries the same `code`, `isRetryable`, `isQuota` and `retryAfter`
  as the exception from `run.result`, so listening to the events is enough.
- `approval:` takes an `ApprovalPolicy`, for example
  `ApprovalPolicy.askFor({Effect.external})`.
- `run.log` is the whole run as JSON, and `replayRun` in `seisei_test` replays
  it with no model.

See [docs/specs/runs.md](../../docs/specs/runs.md).

### Tools on on-device models

Apple Foundation Models and Gemini Nano have structured output but no tool
calling. Wrap them with `withEmulatedTools()` and runs work the same:

```dart
final client = SeiseiClient(provider: onDevice.withEmulatedTools());
final run = client.run(request, tools: [weather]);
```

Each step is one structured generation: the model either calls one tool
with its arguments or answers. For a single-turn model the conversation so
far, tool results included, is written into one prompt. Providers that
already call tools get the request unchanged. A typed `Tool` sends its
input schema; a `Tool.json` tool's JSON Schema is converted when it uses
plain objects, strings, numbers, booleans, lists and string enums, and the
model writes the arguments as JSON text otherwise. Arguments that do not match
go back to the model, as they do for any provider. A tool may not be named
`answer`. The answer does not stream: it arrives as one `TextDelta`, since the
model writes it inside JSON. See
[docs/specs/emulated-tools.md](../../docs/specs/emulated-tools.md).

## Conversations

A `Conversation` keeps a chat's history and starts a run for each turn:

```dart
final chat = Conversation(
  client,
  instructions: 'Answer in one sentence.',
  tools: [weather],
  maxMessages: 40, // oldest whole turns are left out of each request
  privacyPolicy: PrivacyPolicy.cloudAllowed, // on device by default
);
chat.changes.listen((_) => rebuild(chat.history, chat.pending));

final run = chat.send('What is in this photo?', images: [photo]);
await for (final event in run.events) {
  if (event case TextDelta(:final text)) stdout.write(text);
}

await save(chat.toJson());
final restored = Conversation.fromJson(await load(), client);
```

A turn that fails or is cancelled leaves `history` alone and waits in `failed`
for `retry()`. `toJson()` saves only `history`, so keep a failed message
yourself if it should survive a restart. Retrying a finished turn keeps its old
answer until the new one arrives. `undo()` drops the last turn, `ask<T>` asks
for a structured answer, and `sendRequest` sends any `GenerationRequest` under
its own privacy policy. Saved chats include their images, so they can be large.
Pass the instructions, tools and policy again when you restore one. After
`close()`, starting a turn throws a `StateError`.

Cancelling a turn drops the text written so far. To keep it after a Stop button,
collect the `TextDelta`s and start a new conversation from them:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';

/// Stops the answer in progress and keeps the [partial] text of it.
Future<Conversation> stop(Conversation chat, String partial) async {
  final question = chat.pending;
  await chat.close();
  return Conversation(
    chat.client,
    instructions: chat.instructions,
    tools: chat.tools,
    approval: chat.approval,
    privacyPolicy: chat.privacyPolicy,
    // And any other option you set on the first one.
    history: [
      ...chat.history,
      ...question,
      if (partial.isNotEmpty) GenerationMessage.assistant(text: partial),
    ],
  );
}
```

See [docs/specs/conversation.md](../../docs/specs/conversation.md).

## Routing and privacy

`SeiseiRouter` tries registered `SeiseiProvider` implementations in order. It
skips providers that are unavailable, lack a required capability, or are
rejected by the request's privacy policy, and falls back to the next provider
when one throws a `SeiseiException`, except after `cancelled` and `refused`. A
stream falls back only until its first chunk. A router is a provider itself,
so pass it to `SeiseiClient`.

A provider counts as on-device when its availability lists
`ModelCapability.onDeviceInference`; any other provider counts as cloud. The
router enforces the request's `PrivacyPolicy` before calling a provider:

| Policy | On-device provider | Cloud provider |
| --- | --- | --- |
| `onDeviceOnly` | used | never |
| `onDevicePreferred` (default) | used | only with `allowCloudFallback: true` |
| `cloudAllowed` | used | used |

Cloud fallback is off by default, so an on-device-preferred request never
leaves the device unless the app opts in. When it does, the router forwards
the request to the cloud provider as `cloudAllowed`.

The common route is Apple Foundation Models when available, otherwise an
OpenAI-compatible endpoint:

```dart
final router = SeiseiRouter(
  [
    // package:seisei_apple and package:seisei_apple_flutter
    AppleFoundationModelsProvider(
      backend: MethodChannelAppleFoundationModelsBackend(),
    ),
    // package:seisei_openai
    OpenAiCompatibleProvider(model: 'gpt-4.1-mini', apiKey: apiKey),
  ],
  allowCloudFallback: true,
  onDecision: (decision) => log('$decision'),
);
```

`onDecision` receives every decision `generate` makes, including providers
that were selected and then failed. `SeiseiRouter.explain` reports the same
availability, capability, and privacy checks without generating. Each
`RoutingDecision` carries the provider id, whether it was accepted, a reason,
and the `SeiseiErrorCode` of a rejection.

## Retries, logs and usage

Three decorators wrap any `SeiseiProvider` and keep its `id`, so they compose
with each other and with `SeiseiRouter`:

- `provider.withRetry(policy)` retries under a `RetryPolicy`: exponential
  backoff with jitter. A `Retry-After` hint on any of these errors replaces the
  backoff. It retries `network`, `timeout`, `rateLimited` and
  `providerUnavailable` unless you set `retryOn`, and never a used-up quota
  (`isQuota`). Streams retry only before their first chunk. The HTTP providers
  take the same policy as `retry:`, so do not wrap them again.
- `provider.observe(onEvent)` reports a `ProviderRequestStarted`, then a
  `ProviderRequestFinished` (usage, latency, finish reason and the provider
  that served it) or a `ProviderRequestFailed`, for logs, traces and metrics.
- `UsageMeter` adds up requests, failures and tokens per provider id; feed it
  with `observe(meter.record)` and read `meter.snapshot()`. A failed request
  counts no tokens, even when the provider billed for a reply that did not
  decode.

Retry each provider inside the router, so a provider gets its retries before
the router falls back, and observe outside it, so each app request is one
event with the provider that served it:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';

final meter = UsageMeter();

SeiseiProvider productionProvider(SeiseiProvider onDevice, String apiKey) {
  return SeiseiRouter(
    [
      onDevice.withRetry(const RetryPolicy(maxAttempts: 2)),
      OpenAiCompatibleProvider(
        model: 'gpt-4.1-mini',
        apiKey: apiKey,
        retry: const RetryPolicy(),
      ),
    ],
    allowCloudFallback: true,
  ).observe((event) {
    meter.record(event);
    switch (event) {
      case ProviderRequestStarted():
        break;
      case ProviderRequestFinished(:final providerId, :final latency):
        print('$providerId answered in ${latency.inMilliseconds} ms');
      case ProviderRequestFailed(:final error):
        print('generation failed: ${error.code.name}');
    }
  });
}
```

To see every provider a router tried, observe each provider inside it as
well. See
[docs/specs/middleware.md](../../docs/specs/middleware.md).

## Writing a provider

Implement `SeiseiProvider`, and import `package:seisei/provider.dart` next to
`seisei.dart` for the parts every provider shares:

- `checkCanServe(request)` rejects a request the provider cannot serve, for
  its capabilities, its privacy policy or an unavailable model.
- `GenerationAbort` honours the request's `timeout` and `cancellation`.
- `request.buildResponse` turns a finished reply, its text and tool calls,
  into a response, and refuses one that was cut off. `request.decodeText` and
  `request.decodeValue` only check and decode.
- `ReplyStream` turns text deltas into chunks, with partial values and
  `outputOps` for structured output. End the stream with
  `GenerationChunk.done(response)`.
- `parseToolCall` reads a tool call whose arguments are JSON text.

For an HTTP API, [`seisei_http`](../seisei_http/README.md) adds sending,
retries, server-sent events and typed failures; its README has a whole
provider in one file. Run `testProviderErrorConformance` from `seisei_test`
to check timeouts and cancellation.

## More

- [Migrating to 1.0](../../docs/migrating-to-1.0.md)
- [Testing without a model](../seisei_test/README.md)
- [Rendering output as tagflow documents](../seisei_tagflow/README.md)
