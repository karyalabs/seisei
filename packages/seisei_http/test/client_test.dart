@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_http/seisei_http.dart';
import 'package:test/test.dart';

final Uri _url = Uri.parse('https://models.test/v1/chat?key=secret');

void main() {
  late List<http.Response Function()> replies;
  late int sent;
  late ModelHttpClient client;

  setUp(() {
    replies = [];
    sent = 0;
    client = ModelHttpClient(
      service: 'the test API',
      retry: const RetryPolicy(initialDelay: Duration.zero),
      httpClient: MockClient((request) async {
        sent++;
        return replies.removeAt(0)();
      }),
    );
  });

  Future<JsonMap> post({bool isQuota = false}) => client.post(
    _url,
    body: const {'prompt': 'Hi'},
    headers: () => const {},
    abort: GenerationAbort(),
    onFailure: (failure) => failure.toException(
      '${failure.error['message']}',
      isQuota: isQuota,
    ),
  );

  http.Response error(int status, {Map<String, String> headers = const {}}) =>
      http.Response(
        jsonEncode({
          'error': {'message': 'Not now.'},
        }),
        status,
        headers: headers,
      );

  test('should retry what may pass and give up on what will not', () async {
    replies = [
      () => throw http.ClientException('offline'),
      () => error(429, headers: {'retry-after': '0'}),
      () => http.Response('{"ok":true}', 200),
    ];
    expect(await post(), {'ok': true});
    expect(sent, 3);

    replies = [() => error(400)];
    await expectLater(post(), _fails(SeiseiErrorCode.invalidRequest));

    replies = [() => error(429)];
    await expectLater(
      post(isQuota: true),
      _fails(SeiseiErrorCode.rateLimited),
    );
    expect(sent, 5);

    replies = [
      () => error(500, headers: {'x-should-retry': 'false'}),
    ];
    await expectLater(post(), _fails(SeiseiErrorCode.providerUnavailable));
    expect(sent, 6);

    // A redirect will not go away, and neither does an odd body hide a 401.
    replies = [() => error(307)];
    await expectLater(post(), _fails(SeiseiErrorCode.invalidRequest));
    replies = [
      () => http.Response.bytes([0x7B, 0xE9], 401),
    ];
    await expectLater(post(), _fails(SeiseiErrorCode.unauthorized));
    expect(sent, 8);
  });

  test('should fail before sending when a header or URL is wrong', () async {
    // The header is only checked once there is a connection.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final real = ModelHttpClient(service: 'the test API');
    addTearDown(real.close);
    Future<JsonMap> send(String url) => real.post(
      Uri.parse(url),
      body: const {},
      headers: () => const {'x-key': 'SECRET\n'},
      abort: GenerationAbort(),
      onFailure: (failure) => failure.toException('failed'),
    );

    await expectLater(
      send('http://127.0.0.1:${server.port}'),
      throwsA(
        isA<SeiseiException>()
            .having((e) => e.code, 'code', SeiseiErrorCode.unauthorized)
            .having((e) => '$e ${e.source}', 'text', isNot(contains('SECRET'))),
      ),
    );
    await expectLater(
      send('api.test/v1'),
      _fails(SeiseiErrorCode.invalidRequest),
    );
  });

  test('should time out when the client cannot abort a stream', () async {
    final stalled = StreamController<List<int>>();
    addTearDown(stalled.close);
    final client = ModelHttpClient(
      service: 'the test API',
      httpClient: MockClient.streaming(
        (_, _) async => http.StreamedResponse(stalled.stream, 200),
      ),
    );

    final events = client.postForEvents(
      _url,
      body: const {},
      headers: () => const {},
      abort: GenerationAbort(timeout: const Duration(milliseconds: 20)),
      onFailure: (failure) => failure.toException('failed'),
    );

    await expectLater(
      events.drain<void>(),
      _fails(SeiseiErrorCode.timeout),
    );
  });

  test('should keep the query out of error messages', () async {
    replies = List.filled(3, () => throw http.ClientException('offline'));

    await expectLater(
      post(),
      throwsA(
        isA<SeiseiException>()
            .having((e) => e.code, 'code', SeiseiErrorCode.network)
            .having((e) => e.message, 'message', isNot(contains('secret'))),
      ),
    );
  });

  test('should read events up to the end marker', () async {
    replies = [
      () => http.Response(
        ': ping\n\nevent: x\ndata: {"a":\ndata: 1}\n\ndata: 2\n\n'
        'data: [DONE]\n\ndata: {"a":3}\n\n',
        200,
      ),
    ];

    final events = await client
        .postForEvents(
          _url,
          body: const {},
          headers: () => const {},
          abort: GenerationAbort(),
          onFailure: (failure) => failure.toException('failed'),
        )
        .toList();

    expect(events, [
      {'a': 1},
    ]);
  });

  test('should drop an event cut off halfway, but not a whole one', () async {
    for (final (last, count) in [('{"a":2}', 2), ('[DONE]', 2), ('{"a":', 1)]) {
      final bytes = utf8.encode('data: {"a":1}\n\ndata: $last');
      expect(
        await serverSentData(Stream.value(bytes)).toList(),
        hasLength(count),
        reason: last,
      );
    }
  });
}

Matcher _fails(SeiseiErrorCode code) =>
    throwsA(isA<SeiseiException>().having((e) => e.code, 'code', code));
