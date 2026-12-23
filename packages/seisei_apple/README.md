# seisei_apple

Apple Foundation Models provider boundary for Seisei. This package is pure
Dart.

This package contains:

- `AppleFoundationModelsProvider`, which implements Seisei's generic provider contract.
- `AppleFoundationModelsBackend`, the interface a backend implements.
- `FmCliBackend`, a local `/usr/bin/fm` backend for development probes.

Flutter apps on iOS and macOS also add
[`seisei_apple_flutter`](../seisei_apple_flutter/README.md), which ships the
native plugin and `MethodChannelAppleFoundationModelsBackend`.

## Getting started

Foundation Models needs iOS 26 or macOS 26 on a device with Apple
Intelligence turned on.

Until 1.0 is on pub.dev, add `seisei`, `seisei_apple` and `seisei_apple_flutter` from git, as
[Install from git](../../README.md#install-from-git) shows.

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_apple/seisei_apple.dart';
import 'package:seisei_apple_flutter/seisei_apple_flutter.dart';

final provider = AppleFoundationModelsProvider(
  backend: MethodChannelAppleFoundationModelsBackend(),
);

Future<String> summarise(String note) async {
  final availability = await provider.availability();
  if (!availability.isAvailable) {
    // For example Apple Intelligence is off; fall back or explain.
    return 'Unavailable: ${availability.reason}';
  }
  final response = await SeiseiClient(provider: provider).generateText(
    'Summarise in one line: $note',
    privacyPolicy: PrivacyPolicy.onDeviceOnly,
  );
  return response.value;
}
```

Structured output works the same as on any provider: call
`generateStructured`. To fall back to a cloud model when the
device has no Foundation Models, put both providers in a `SeiseiRouter`.


## First Run

On macOS 27 machines that provide `/usr/bin/fm`, the fastest smoke path is:

```sh
fm available --model system
fm respond --no-stream 'Reply with exactly: seisei-ok'
```

To verify Seisei itself can use local AFM, run the package smoke command:

```sh
dart run bin/local_afm_smoke.dart
dart run bin/local_afm_smoke.dart --schema
dart run bin/local_afm_smoke.dart --stream
```

That command uses `FmCliBackend`, `AppleFoundationModelsProvider`, and
`SeiseiClient` to send the prompt through the local system model. A passing run
prints `providerId: apple_foundation_models` and `response: seisei-ok`. The `--schema`
variant sends an `ObjectSchema` (the CLI backend writes it to a temporary
FoundationModels schema file for `fm --schema`) and expects
`response: seisei-schema-ok`. The `--stream` variant verifies that
real streaming chunks arrive and that Seisei emits a terminal value. For
schema-backed streams, safe intermediate structured snapshots are also decoded
into `GenerationChunk.partialValue` while raw snapshots remain available in
`GenerationChunk.rawValue`; changed structured paths are exposed as value patch ops through
`GenerationChunk.outputOps`.

### Private Cloud Compute

Only the on-device system model is supported. Since iOS 27 and macOS 27,
FoundationModels also has a public
[`PrivateCloudComputeLanguageModel`](https://developer.apple.com/documentation/foundationmodels/privatecloudcomputelanguagemodel).
Apps need Apple's managed `com.apple.developer.private-cloud-compute`
entitlement to use it, and the native bridge does not reach it yet. It would
be a provider of its own, because requests leave the device.

The repository keeps machine probes for `fm` and the SDK.
`tool/local_pcc_interactive_smoke.zsh` checks direct `fm --model pcc` access
from a real terminal PTY, `tool/local_afm_pcc_context_matrix.zsh` checks
direct system and PCC access alongside the Seisei system-model smoke,
`dart tool/validate.dart --local-pcc` runs the `fm` PCC probes from a Dart
subprocess, and `tool/foundation_models_pcc_sdk_audit.zsh` checks whether the
local SDK has the public PCC model API.

For a minimal Flutter host and calling the native bridge directly, see
`seisei_apple_flutter`.

For schema-backed generation, set the request's `schema`. The provider
encodes it as a FoundationModels schema, sends it to the native bridge with
the request, and validates the reply against the schema before decoding:

```dart
const schema = ObjectSchema(
  name: 'Draft',
  required: {
    'author': ObjectSchema(name: 'Author', required: {'name': StringSchema()}),
    'count': IntegerSchema(minimum: 0, maximum: 10),
    'published': BooleanSchema(),
    'status': StringSchema(oneOf: ['draft', 'published']),
    'title': StringSchema(),
  },
);
final provider = AppleFoundationModelsProvider(
  backend: MethodChannelAppleFoundationModelsBackend(),
);
final response = await SeiseiClient(provider: provider).generateStructured(
  prompt: 'Draft a post about hiking.',
  schema: schema,
  fromJson: (json) => json['title']! as String,
  instructions: 'Keep titles under five words.',
  options: const GenerationOptions(temperature: 0.2),
);
```

The native bridge in `seisei_apple_flutter` is intentionally narrow; see its
README for what it sends. Conversations with earlier turns in `messages`,
images, stop sequences, seeds and tools are rejected as unsupported
capabilities, so a `SeiseiRouter` moves those requests to another provider.

### Errors

Guardrail violations and refusals are `refused`, rate and concurrency limits
are `rateLimited`, a request over the context window is
`contextLengthExceeded`, a native timeout is `timeout`, and native decoding
failures are `decodeFailed`. A schema the model cannot generate, such as one
with `Schema.json`, is `unsupportedCapability`. Anything else, such as Apple
Intelligence being off, is `providerUnavailable`, so a router can fall back.

`availability()` never throws: on a platform without the plugin or the `fm`
CLI, the provider is unavailable, so it is safe in a router everywhere.

Foundation Models cuts a reply off at `maxOutputTokens` without saying so, so
a request that sets it gets a `null` finish reason. It takes a temperature
from 0 to 1; a higher one is sent as 1.

### Multi-turn sessions

Each request runs in a fresh session unless you opt in to keeping one.
`openSession()` returns a provider whose requests continue the same native
transcript, so the model sees the earlier prompts and replies:

```dart
final provider = AppleFoundationModelsProvider(
  backend: MethodChannelAppleFoundationModelsBackend(),
);
final chat = provider.openSession();
try {
  await chat.generate(
    GenerationRequest.text(
      'My name is Ada.',
      instructions: 'Answer in one sentence.',
    ),
  );
  final reply = await chat.generate(
    GenerationRequest.text('What is my name?'),
  );
  print(reply.value);
} finally {
  await chat.close();
}
```

The session keeps the instructions of its first request, and its requests
must not overlap. `FmCliBackend` has no sessions, so a session on it fails
with `unsupportedCapability`.

### Tools

Foundation Models in Seisei has structured output but no native tool
calling. Wrap the provider with `withEmulatedTools()` from `seisei` and
`client.run` with tools works on the device:

```dart
final provider = AppleFoundationModelsProvider(
  backend: MethodChannelAppleFoundationModelsBackend(),
).withEmulatedTools();
final run = SeiseiClient(provider: provider).run(request, tools: [weather]);
```

Each step is one guided generation whose schema is a tagged union: call one
tool with its arguments, or answer. The conversation so far, tool results
included, is written into the prompt, so wrap the plain provider rather
than an `openSession()` one. Foundation Models wants a name for every object
in a schema; one without a `name` is named after its path.

### Structured streaming

Schema-backed streams preserve raw intermediate structured snapshots and decode
safe partial snapshots into `GenerationChunk.partialValue`. They also derive
`GenerationChunk.outputOps` (kiso `ValueOp`s with JSON Pointer paths) from
consecutive structured snapshots when the backend emits snapshot objects.
`FoundationModelsSchemaEncoder` covers verified generic `ObjectSchema` features:
nested objects, string enums, field-level `anyOf` unions, discriminated object
unions, explicit null union variants, numeric ranges, string patterns, arrays,
and optional fields.

If you want the typed Seisei client layer, add a direct `seisei` dependency in
the host app and build `AppleFoundationModelsProvider` on top of the native
backend.

CI tests use fake backends; `/usr/bin/fm` and local Apple Foundation Models
are optional validation only.
