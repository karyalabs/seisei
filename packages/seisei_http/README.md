# seisei_http

HTTP plumbing for [Seisei](https://github.com/karyalabs/seisei) providers:
sending with retries and cancellation, server-sent events and typed
failures. Pure Dart.

Apps do not need this package. Use it to write a provider for a model API
that Seisei does not cover, together with `package:seisei/provider.dart`,
which checks requests and decodes replies.

## A whole provider

This one talks to a made-up API that takes a prompt and streams text:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_http/seisei_http.dart';

final class AcmeProvider implements SeiseiProvider {
  AcmeProvider({required this.token, RetryPolicy? retry})
    : _http = ModelHttpClient(service: 'the Acme API', retry: retry);

  final Future<String> Function() token;
  final ModelHttpClient _http;

  static final _url = Uri.parse('https://api.acme.example/v1/generate');

  @override
  String get id => 'acme';

  @override
  Future<ProviderAvailability> availability() async =>
      ProviderAvailability.available(
        capabilities: {ModelCapability.streaming},
      );

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    // Capabilities and the privacy policy, before anything is sent.
    await checkCanServe(request);
    final abort = _abortFor(request);
    try {
      final reply = await _http.post(
        _url,
        body: _body(request),
        headers: _headers,
        abort: abort,
        onFailure: _failure,
      );
      return request.buildResponse(
        text: reply['text'] as String?,
        providerId: id,
        rawValue: reply,
      );
    } finally {
      abort.close();
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await checkCanServe(request, streaming: true);
    final abort = _abortFor(request);
    final reply = ReplyStream(request, providerId: id);
    try {
      await for (final event in _http.postForEvents(
        _url,
        body: {..._body(request), 'stream': true},
        headers: _headers,
        abort: abort,
        onFailure: _failure,
      )) {
        if (event['delta'] case final String delta) yield reply.add(delta);
      }
      yield GenerationChunk.done(
        request.buildResponse(text: reply.text, providerId: id),
      );
    } finally {
      abort.close();
    }
  }

  GenerationAbort _abortFor(GenerationRequest<Object?> request) =>
      GenerationAbort(
        timeout: request.timeout,
        cancellation: request.cancellation,
      );

  Map<String, Object?> _body(GenerationRequest<Object?> request) => {
    'prompt': request.prompt,
    'temperature': ?request.options.temperature,
  };

  // Runs before every attempt, so a retry gets a fresh token.
  Future<Map<String, String>> _headers() async => {
    'authorization': 'Bearer ${await token()}',
  };

  SeiseiException _failure(HttpFailure failure) => failure.toException(
    'Acme returned HTTP ${failure.status}: ${failure.error['message']}',
    // Only what the status does not say.
    code: failure.error['code'] == 'prompt_too_long'
        ? SeiseiErrorCode.contextLengthExceeded
        : null,
  );
}
```

Report every capability the provider handles, such as
`structuredGeneration`, and only those: a request that needs another one fails
in `checkCanServe`, and a router moves on.

## Failures

`ModelHttpClient` fails only with a `SeiseiException`:

| What happened | Code |
| --- | --- |
| No connection, or one lost during the reply | `network` |
| `headers` threw, or a header value HTTP does not allow | `unauthorized`, or the `SeiseiException` that `headers` threw |
| A URL that is not `http` or `https` | `invalidRequest` |
| The request's timeout or cancellation | `timeout`, `cancelled` |
| A reply or event that is not valid JSON | `decodeFailed` |
| An error status | what `onFailure` returns |

`HttpFailure.toException` picks the code from the status unless you pass one:

| Status | Code |
| --- | --- |
| 401, 402, 403 | `unauthorized` |
| 408, 504 | `timeout` |
| 429 | `rateLimited`, with the `Retry-After` hint |
| any other 4xx, or a redirect | `invalidRequest` |
| anything else | `providerUnavailable` |

Pass `isQuota: true` for a 429 that means an allowance is used up, so it is
not retried.

The `RetryPolicy` decides on that code, also for an exception from `headers`. A reply that has started is never
retried. Error messages name the URL without its query, which can hold a key.

## Tests

Pass a `MockClient` from `package:http/testing.dart` as `httpClient`, and run
`testProviderErrorConformance` from `seisei_test` to check timeouts and
cancellation.
