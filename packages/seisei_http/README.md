# seisei_http

HTTP plumbing for [Seisei](https://github.com/karyalabs/seisei) providers:
sending with retries and cancellation, server-sent events and typed
failures. Pure Dart.

Apps do not need this package. Use it to write a provider for a model API
that Seisei does not cover, together with `package:seisei/provider.dart`,
which checks requests and decodes replies.

## A whole provider

This one talks to a made-up API with text, structured output, tools and
streaming:

<!-- readme-snippet: check -->
```dart
import 'dart:convert';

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
        capabilities: {
          ModelCapability.streaming,
          ModelCapability.multiTurn,
          ModelCapability.structuredGeneration,
          ModelCapability.toolCalling,
        },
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
      return _response(request, reply, reply['text'] as String?);
    } finally {
      abort.close();
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await checkCanServe(request, streaming: true);
    final abort = _abortFor(request);
    final text = ReplyStream(request, providerId: id);
    JsonMap? end;
    try {
      await for (final event in _http.postForEvents(
        _url,
        body: {..._body(request), 'stream': true},
        headers: _headers,
        abort: abort,
        onFailure: _failure,
      )) {
        if (event['delta'] case final String delta) yield text.add(delta);
        // Acme's last event: the stop reason, tool calls and usage.
        if (event['stop_reason'] != null) end = event;
      }
      if (end == null) {
        // The connection closed early. Half a reply is not a reply.
        throw const SeiseiException(
          SeiseiErrorCode.network,
          'Acme ended the stream before the reply was complete.',
        );
      }
      yield GenerationChunk.done(_response(request, end, text.text));
    } finally {
      abort.close();
    }
  }

  /// Checks and decodes a finished [reply].
  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    JsonMap reply,
    String? text,
  ) {
    final finishReason = switch (reply['stop_reason']) {
      'end' => FinishReason.stop,
      'max_tokens' => FinishReason.length,
      'tools' => FinishReason.toolCalls,
      _ => FinishReason.other,
    };
    return request.buildResponse(
      text: text,
      toolCalls: [
        for (final call in reply['tool_calls'] as List? ?? const [])
          if (call case {
            'id': final String id,
            'name': final String name,
            'arguments': final String json,
          })
            ToolCall(
              id: id,
              name: name,
              arguments: parseToolArguments(
                name,
                json,
                finishReason: finishReason,
              ),
            ),
      ],
      providerId: id,
      finishReason: finishReason,
      usage: switch (reply['usage']) {
        {'input': final int input, 'output': final int output} =>
          GenerationUsage(inputTokens: input, outputTokens: output),
        _ => null,
      },
      rawValue: reply,
    );
  }

  GenerationAbort _abortFor(GenerationRequest<Object?> request) =>
      GenerationAbort(
        timeout: request.timeout,
        cancellation: request.cancellation,
      );

  Map<String, Object?> _body(GenerationRequest<Object?> request) => {
    'messages': [
      if (request.instructions case final text?)
        {'role': 'system', 'text': text},
      for (final message in request.messages)
        {
          'role': message.role.name,
          'text': ?message.toolResult?.contentText ?? message.text,
          'tool_call_id': ?message.toolResult?.callId,
          if (message.toolCalls.isNotEmpty)
            'tool_calls': [
              for (final call in message.toolCalls)
                {
                  'id': call.id,
                  'name': call.name,
                  'arguments': jsonEncode(call.arguments),
                },
            ],
        },
    ],
    'tools': [
      for (final tool in request.tools)
        {
          'name': tool.name,
          'description': tool.description,
          'parameters': tool.parameters,
        },
    ],
    'schema': ?request.schema?.toJsonSchema(),
    'temperature': ?request.options.temperature,
    'max_tokens': ?request.options.maxOutputTokens,
  };

  // Runs before every attempt, so a retry gets a fresh token.
  Future<Map<String, String>> _headers() async => {
    'authorization': 'Bearer ${await token()}',
  };

  SeiseiException _failure(HttpFailure failure) {
    // `error` is empty when the body is not JSON, such as a proxy's page.
    final detail = failure.error['message'];
    return failure.toException(
      'Acme returned HTTP ${failure.status}'
      '${detail == null ? '.' : ': $detail'}',
      // Only what the status does not say.
      code: failure.error['code'] == 'prompt_too_long'
          ? SeiseiErrorCode.contextLengthExceeded
          : null,
    );
  }
}
```

Report every capability the provider handles, and only those: a request that
needs another one, such as `imageInput` here, fails in `checkCanServe`, and a
router moves on. Two things are easy to miss:

- A stream that stops early must fail with `network`. Wait for the API's own end
  marker, or half a reply passes for a whole one.
- A missing key is `unauthorized`, not `providerUnavailable`, which would be
  retried. When `availability()` reports a missing key, throw that yourself
  before `checkCanServe`.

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
| 429 | `rateLimited` |
| any other 4xx, or a redirect | `invalidRequest` |
| anything else | `providerUnavailable` |

The `Retry-After` header becomes `retryAfter`, which the `RetryPolicy` honours
on every error it retries. Pass `isQuota: true` for a 429 that means an
allowance is used up, so it is not retried.

The `RetryPolicy` decides on that code, also for an exception from `headers`. A
reply that has started is never retried. Error messages name the URL without its
query, which can hold a key.

## Tests

Pass a `MockClient` from `package:http/testing.dart` as `httpClient`, and run
`testProviderErrorConformance` from `seisei_test` to check timeouts and
cancellation.
