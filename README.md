# Seisei

Typed AI for Dart and Flutter apps. Ask a model for text or for one of your
own Dart types, on the device first and in the cloud only when you allow it.

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_apple/seisei_apple.dart';
import 'package:seisei_apple_flutter/seisei_apple_flutter.dart';

final client = SeiseiClient(
  provider: AppleFoundationModelsProvider(
    backend: MethodChannelAppleFoundationModelsBackend(),
  ),
);

Future<String> suggestName() async {
  final reply = await client.generateText('Suggest a name for a hiking app.');
  return reply.value;
}
```

This runs on Apple's on-device model, with no key and no network. The same
code runs on Gemini Nano, Ollama, OpenAI, Anthropic or Gemini: change the
provider, not the request.

With a schema, the reply is checked before your code sees it:

```dart
final trip = await client.generateStructured(
  prompt: 'Plan a day hike near Pune.',
  schema: Trip.schema,
  fromJson: Trip.fromJson,
);
print(trip.value.title);
```

What you get:

- **Text and structured output**, whole or streamed, with typed partial
  values while the model is still writing.
- **Privacy in code.** Requests stay on the device by default. A
  `SeiseiRouter` moves on to a cloud model only if you turn that on.
- **Tools and runs.** Typed tools that declare their effect, and a run you can
  watch, approve, cancel, save and replay. They work on on-device models too.
- **Conversations** with history, retry, undo and saving.
- **Typed errors** that say what to do next, and one retry policy for every
  provider.
- **Tests without a model**, through scripted providers and replayed runs.

## Quick links

- [Install from git](#install-from-git)
- [Getting started and the core API](packages/seisei/README.md)
- [Migrating to 1.0](docs/migrating-to-1.0.md)
- [Chat example](examples/chat/README.md): streaming Markdown, structured
  cards and an app action in one Flutter app
- [Offline example](examples/basic_cli/README.md): structured output from the
  command line, with no model
- [Specs](docs/specs) and [contributor guide](AGENTS.md)

## Packages

Start with `seisei` and the provider you want. Every package shares one
version.

| Package | What it does |
| --- | --- |
| [`seisei`](packages/seisei/README.md) | Client, requests, schemas, tools, runs, conversations, routing and retries |
| **On-device models** | |
| [`seisei_apple`](packages/seisei_apple/README.md) | Apple Foundation Models provider |
| [`seisei_apple_flutter`](packages/seisei_apple_flutter/README.md) | Its iOS and macOS plugin |
| [`seisei_android`](packages/seisei_android/README.md) | Gemini Nano provider |
| [`seisei_android_flutter`](packages/seisei_android_flutter/README.md) | Its Android plugin (ML Kit) |
| **Cloud and local servers** | |
| [`seisei_openai`](packages/seisei_openai/README.md) | OpenAI, Azure OpenAI, OpenRouter, Ollama, LM Studio and other compatible servers |
| [`seisei_anthropic`](packages/seisei_anthropic/README.md) | Claude models through the Anthropic API |
| [`seisei_gemini`](packages/seisei_gemini/README.md) | Gemini models through the Google Gemini API |
| [`seisei_chatgpt`](packages/seisei_chatgpt/README.md) | Sign in with ChatGPT, billed to the person's plan |
| [`seisei_http`](packages/seisei_http/README.md) | HTTP parts for writing your own provider |
| **App features** | |
| [`seisei_generator`](packages/seisei_generator/README.md) | Schemas and decoders from annotated classes |
| [`seisei_tagflow`](packages/seisei_tagflow/README.md) | Model output as tagflow documents, rendered with `tagflow_flutter` |
| [`seisei_kata`](packages/seisei_kata/README.md) | kata agent sessions as tools |
| [`seisei_intents`](packages/seisei_intents/README.md) | App actions as tools, and App Intents source generation |
| [`seisei_intents_flutter`](packages/seisei_intents_flutter/README.md) | The iOS and macOS bridge for App Intents |
| [`seisei_apple_intents`](packages/seisei_apple_intents/README.md) | Swift package for hand-written or generated App Intents |
| [`seisei_test`](packages/seisei_test/README.md) | Scripted providers, run replay and matchers |

Packages ending in `_flutter` are plugins. The other Dart packages are pure
Dart, so they also work in command-line tools and on servers.

`seisei_schema`, `seisei_router`, `seisei_flutter_intents`, `seisei_ui` and
[`seisei_flutter`](packages/discontinued/seisei_flutter/README.md) are
discontinued. The [migration guide](docs/migrating-to-1.0.md) says what
replaced them.

## Status

Seisei is on its way to 1.0 and is not stable yet. pub.dev still has the
older `0.1.0-dev` packages; the API described here is on the `rebuild` branch.
It needs Dart 3.14 or Flutter 3.50.

### Install from git

Until 1.0 is published, `dart pub add` cannot find these versions. Copy this
into your `pubspec.yaml` instead, and swap `seisei_openai` for the provider
you want:

```yaml
environment:
  sdk: ^3.14.0

dependencies:
  seisei: any
  seisei_openai: any

dev_dependencies:
  seisei_test: any
  test: any

# The packages ask for one another by version, so each one is listed here.
dependency_overrides:
  seisei:
    git:
      url: https://github.com/karyalabs/seisei.git
      ref: rebuild
      path: packages/seisei
  seisei_openai:
    git:
      url: https://github.com/karyalabs/seisei.git
      ref: rebuild
      path: packages/seisei_openai
  seisei_test:
    git:
      url: https://github.com/karyalabs/seisei.git
      ref: rebuild
      path: packages/seisei_test
```

Every other package works the same way: an `any` dependency and an override
with its folder under `packages/`. Add the ones a package builds on too:

| Package | Also add |
| --- | --- |
| `seisei_apple_flutter` | `seisei_apple` |
| `seisei_android_flutter` | `seisei_android` |
| `seisei_intents_flutter` | `seisei_intents` |
| `seisei_chatgpt` | `seisei_openai` |
| `seisei_tagflow`, to render its documents | `tagflow` and `tagflow_flutter`, from `https://github.com/karyalabs/tagflow.git` |

`dart pub upgrade` picks up new commits. Put a commit hash in `ref:` to stay
on one.

## Development

```sh
dart tool/validate.dart
```

This formats, analyzes, compiles the README examples and runs every test. It
needs Flutter, because the workspace includes plugins. On macOS it also runs
the Swift tests. On a Mac with `/usr/bin/fm`,
`dart tool/validate.dart --local-afm` tries the real on-device model. See
[AGENTS.md](AGENTS.md) for the rest.
