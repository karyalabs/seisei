# seisei_test

Deterministic fake providers and assertions for Seisei tests.

This package is intended for tests and offline examples. It does not call Apple Foundation Models, cloud providers, network services, or hidden credentials.

`FakeProvider` can script text deltas, raw partial structured snapshots, and a
terminal raw value so tests can cover streaming UIs without external model
calls.

Both fakes behave like a real provider. They check a scripted value against the
request's `schema`, and refuse a request while `available` is false
(`providerUnavailable`), when it needs a capability they lack
(`unsupportedCapability`), or when a fake without
`ModelCapability.onDeviceInference` gets a request that may not leave the device
(`privacyPolicyRejected`). `ScriptedProvider` is an on-device model by default;
pass `capabilities` without `onDeviceInference` to script a cloud model.

`ScriptedProvider` answers each request with the next scripted reply (a
value, tool calls, an error or a reply that never arrives) and records every
request, for multi-step flows such as `SeiseiClient.run` and router
fallback. A reply can report token `usage`. `ReplayProvider` and `replayRun`
replay a saved `RunLog`, answering approvals as the log did and failing where it
failed, so a recorded agent flow, or a bug report, is a plain unit test.
`testProviderErrorConformance` registers the timeout and cancellation tests
every provider should pass, and `throwsSeiseiError` matches a
`SeiseiException` by code.

## Getting started

[Add it from git](../../README.md#install-from-git) under `dev_dependencies`.

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

void main() {
  test('should fall back to the backup provider', () async {
    final primary = ScriptedProvider(
      id: 'primary',
      replies: const [
        ScriptedReply.error(
          SeiseiException(SeiseiErrorCode.providerUnavailable, 'down'),
        ),
      ],
    );
    final backup = ScriptedProvider(
      id: 'backup',
      replies: const [ScriptedReply.value('hello')],
    );
    final client = SeiseiClient(
      provider: SeiseiRouter([primary, backup]),
    );

    final response = await client.generate(
      GenerationRequest.text(
        'Hi',
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      ),
    );

    expect(response.value, 'hello');
    expect(backup.requests.single.prompt, 'Hi');
  });
}
```
