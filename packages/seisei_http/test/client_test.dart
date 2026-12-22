import 'dart:convert';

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
}

Matcher _fails(SeiseiErrorCode code) =>
    throwsA(isA<SeiseiException>().having((e) => e.code, 'code', code));
