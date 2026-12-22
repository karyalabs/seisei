# AGENTS.md

Guidance for coding agents working in this repository.

## Workspace

Seisei is a Dart pub workspace (root `pubspec.yaml`) of Dart and Flutter
packages for typed AI contracts in Flutter apps:

- `packages/seisei`: core API, `SeiseiClient`, provider contracts, tools,
  runs, conversations, routing and retries (pure Dart). Schemas, value
  patches, envelopes and `DecodeException` come from the shared `kiso`
  package, which `package:seisei/seisei.dart` re-exports.
  `package:seisei/provider.dart` is a second library with the parts provider
  authors share; apps do not import it
- `packages/seisei_test`: deterministic fakes and test utilities (pure Dart)
- `packages/seisei_http`: HTTP plumbing the cloud providers share:
  `ModelHttpClient` (retries, cancellation, server-sent events) and
  `HttpFailure` (status to `SeiseiErrorCode`) (pure Dart)
- `packages/seisei_openai`: OpenAI-compatible chat completions and Responses
  API providers (pure Dart; tests use a local fake server, never the network)
- `packages/seisei_anthropic`: Anthropic Messages API provider (pure Dart)
- `packages/seisei_gemini`: Google Gemini API provider (pure Dart)
- `packages/seisei_chatgpt`: Sign in with ChatGPT, which builds a
  `seisei_openai` provider billed to the person's plan (pure Dart, `dart:io`)
- `packages/seisei_generator`: `build_runner` generator for `@GenerateSchema`
  classes (pure Dart). Its `test/models/*.g.dart` fixtures are committed; run
  `dart run build_runner build` in that package after changing the generator
  or the fixtures, and the golden test fails until they match
- `packages/seisei_apple`: Apple Foundation Models provider (pure Dart)
- `packages/seisei_apple_flutter`: the iOS/macOS Flutter plugin and
  method-channel backend for `seisei_apple`, with the `SeiseiAppleCore`
  Swift package in `darwin/seisei_apple_flutter`
- `packages/seisei_android`: Gemini Nano provider and backend interface
  (pure Dart); `packages/seisei_android_flutter` is its Android plugin (ML
  Kit GenAI Prompt API, Kotlin)
- `packages/seisei_intents`: app-action contracts, tool mapping and App Intent
  codegen, including the `generate_apple_intents` CLI (pure Dart)
- `packages/seisei_intents_flutter`: the Flutter App Intents runtime bridge
  and iOS/macOS plugin
- `packages/seisei_tagflow`: model output as tagflow documents (pure
  Dart): `run.markdownDocument()`, `TagflowOutput` (block schema, request,
  decode under a `ContentPolicy`) and `TagflowOutputStream` for streamed
  structured output
- `packages/seisei_kata`: kata agent sessions as Seisei tools (pure Dart):
  `session.tools()` gives a read tool and an apply tool over the session's
  grants
- `packages/seisei_apple_intents`: `SeiseiAppleIntents` Swift package
- `packages/discontinued/*`: final releases of the retired `seisei_schema`,
  `seisei_router`, `seisei_flutter_intents` and `seisei_ui` packages, and the
  retired, never-published `seisei_flutter` (outside the workspace, not
  analyzed; replaced by `seisei_tagflow` + `tagflow_flutter`); do not add
  code here
- `examples/basic_cli`: offline CLI example
- `examples/chat`: Flutter chat example (`seisei_tagflow` streaming and
  `TagflowView`, structured card, App Intent action); its widget tests run in
  `tool/validate.dart`

Specs live in `docs/specs/`, architecture notes in `docs/architecture/`. A
breaking change also goes in `docs/migrating-to-1.0.md`.

## Toolchain

- Flutter is pinned in `.fvmrc` (shared with Tagflow); CI reads the same file.
  Use `fvm` or install that exact version.
- Dart SDK constraint for every package is `>=3.14.0 <4.0.0`, and
  `flutter: ">=3.50.0"` for Flutter packages. Flutter 3.50 (Dart 3.14) is
  the floor for the whole Canvas stack.
- Every package shares one version; bump them together.
- Lints come from `very_good_analysis` (same set as Tagflow) via the root
  `analysis_options.yaml`.

## Validation

Run the full gate from the repo root before pushing:

```sh
dart tool/validate.dart
```

It runs `flutter pub get`, `dart format --set-exit-if-changed .`,
`dart analyze --fatal-infos`, `tool/check_readme_snippets.dart` (which
compiles every README Dart block marked `<!-- readme-snippet: check -->`),
every package's tests, the CLI example, and on macOS `swift test` for
`SeiseiAppleIntents` and the `seisei_apple_flutter` bridge core.

The SDK floor is Dart 3.14 and Flutter 3.50 (the first Flutter with Dart
3.14.0). The `minimum-sdk` CI job analyzes and tests the published packages
on Flutter 3.50.0; raise the
pubspec bounds and that job together. Apple-only smoke flags
(`--local-afm`, `--local-pcc`, ...) and `--local-ollama` are local checks, not
CI gates.

## Writing a provider

A provider package holds only what is specific to its API: request and reply
mapping, and its error codes. Everything else is shared, so do not copy it
from another provider:

- Call `checkCanServe` first in `generate` and `stream`. Report a capability
  only if the provider honours it; a request is never served in part.
- Make one `GenerationAbort` per request and close it in a `finally`.
- Finish with `request.decodeText` (or `decodeValue`), pass it the finish
  reason so a cut-off reply is `truncated`, and stream through `ReplyStream`
  with `GenerationChunk.done` last.
- HTTP providers send through `ModelHttpClient` and build failures with
  `HttpFailure.toException`, passing `code` only for what the status does not
  say, such as `contextLengthExceeded`. Set `isQuota` when an allowance is
  used up.
- Fail only with `SeiseiException`. `providerUnavailable` means the model or
  service is not working now, `invalidRequest` that sending the same request
  again cannot work, and `network` that the service was not reached or the
  connection was lost. `RetryPolicy` and apps act on these codes.
- Keys never appear in URLs, error messages or logs.
- Test with `MockClient` or a local fake server, never the network, and run
  `testProviderErrorConformance` from `seisei_test`.

`packages/seisei_http/README.md` has a whole provider in one file.

## Working agreements

- Keep core packages provider-neutral. Apple, Flutter runtime, and renderer
  code belongs in the optional packages.
- During the rebuild, the Canvas stack depends on itself through git, not
  pub.dev: `kiso` from its `main` branch, `tagflow` and `tagflow_flutter`
  from tagflow's `rebuild` branch. The root `pubspec.yaml` overrides `kiso`
  and `tagflow` to the same git sources, because tagflow's packages ask for
  hosted versions. `flutter pub upgrade` picks up merged changes. Packages
  are published only at release milestones, after switching every git
  dependency back to a version in one pass. To work against local
  checkouts, put a git-ignored `pubspec_overrides.yaml` at the repo root
  that overrides them with paths.
- Other packages use kiso types through `package:seisei/seisei.dart`. Model
  output that fails its schema is a `SeiseiException` (`decodeFailed`);
  wire and log decoding throws kiso's `DecodeException`.
- Only `seisei_tagflow` and the chat example may depend on `tagflow` (and
  only the chat example on `tagflow_flutter`). Only `seisei_kata` depends
  on `kata`.
- Every package not named `*_flutter` stays free of Flutter.
  `tool/check_pure_dart.dart` (run by `validate.dart`) enforces its list; add
  a new package there. Flutter plugin code for a provider or bridge goes in a
  `<name>_flutter` package next to the pure-Dart core.
- Prefer spec-driven changes: update or add a spec in `docs/specs/` for new
  behaviour.
- Use conventional commits, scoped when a scope fits, e.g. `feat(router): x`
  or `fix(apple): y`.
