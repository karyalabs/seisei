import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_gemini/seisei_gemini.dart';
import 'package:test/test.dart';

/// A scripted reply: a JSON body, or server-sent events when `events` is
/// set.
typedef _Reply = ({int status, Object? body, List<Object?>? events});

_Reply _json(Object? body, {int status = 200}) =>
    (status: status, body: body, events: null);

_Reply _sse(List<Object?> events) => (status: 200, body: null, events: events);

Map<String, Object?> _candidate(
  List<Map<String, Object?>> parts, {
  String? finishReason = 'STOP',
  Map<String, Object?>? usage,
}) => {
  'candidates': [
    {
      'content': {'role': 'model', 'parts': parts},
      'finishReason': ?finishReason,
    },
  ],
  'usageMetadata': ?usage,
  'modelVersion': 'gemini-test',
};

void main() {
  late List<_Reply> replies;
  late List<http.BaseRequest> requests;
  late List<Map<String, Object?>> bodies;
  late GeminiProvider provider;

  GeminiProvider build({RetryPolicy? retry}) => GeminiProvider(
    model: 'gemini-test',
    apiKey: 'test-key',
    retry: retry,
    httpClient: MockClient.streaming((request, body) async {
      requests.add(request);
      bodies.add(
        jsonDecode(await utf8.decodeStream(body)) as Map<String, Object?>,
      );
      final reply = replies.removeAt(0);
      final text = switch (reply.events) {
        final events? => [
          for (final event in events) 'data: ${jsonEncode(event)}\r\n\r\n',
        ].join(),
        null => jsonEncode(reply.body),
      };
      return http.StreamedResponse(
        Stream.value(utf8.encode(text)),
        reply.status,
      );
    }),
  );

  setUp(() {
    replies = [];
    requests = [];
    bodies = [];
    provider = build();
  });

  GenerationRequest<String> textRequest({
    GenerationOptions options = const GenerationOptions(),
    List<ToolDefinition> tools = const [],
  }) => GenerationRequest<String>(
    prompt: 'Say hi',
    instructions: 'Be brief.',
    options: options,
    tools: tools,
    decode: (raw) => raw as String? ?? '',
    privacyPolicy: PrivacyPolicy.cloudAllowed,
  );

  test('should send the generateContent request shape', () async {
    replies.add(
      _json(
        _candidate(
          [
            {'text': 'Hi'},
          ],
          usage: {
            'promptTokenCount': 4,
            'candidatesTokenCount': 2,
            'thoughtsTokenCount': 3,
          },
        ),
      ),
    );

    final response = await provider.generate(
      textRequest(
        options: const GenerationOptions(
          temperature: 0.2,
          maxOutputTokens: 64,
          stopSequences: ['END'],
          seed: 7,
        ),
      ),
    );

    expect(response.value, 'Hi');
    expect(response.finishReason, FinishReason.stop);
    expect(response.usage?.inputTokens, 4);
    expect(response.usage?.outputTokens, 5);
    final request = requests.single;
    expect(
      request.url.toString(),
      'https://generativelanguage.googleapis.com/v1beta/models/'
      'gemini-test:generateContent',
    );
    expect(request.headers['x-goog-api-key'], 'test-key');
    expect(bodies.single, {
      'systemInstruction': {
        'parts': [
          {'text': 'Be brief.'},
        ],
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            {'text': 'Say hi'},
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.2,
        'maxOutputTokens': 64,
        'stopSequences': ['END'],
        'seed': 7,
      },
    });
  });

  test('should send images before the text', () async {
    replies.add(
      _json(
        _candidate([
          {'text': 'A cat.'},
        ]),
      ),
    );
    final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]);

    await provider.generate(
      GenerationRequest.text(
        'What is this?',
        images: [
          GenerationImage.bytes(png),
          GenerationImage.url(Uri.parse('https://pics.test/cat.webp')),
        ],
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      ),
    );

    expect(bodies.single['contents'], [
      {
        'role': 'user',
        'parts': [
          {
            'inlineData': {'mimeType': 'image/png', 'data': base64Encode(png)},
          },
          {
            'fileData': {
              'mimeType': 'image/webp',
              'fileUri': 'https://pics.test/cat.webp',
            },
          },
          {'text': 'What is this?'},
        ],
      },
    ]);
  });

  test('should fail when a stream ends before the reply is complete', () async {
    replies.add(
      _sse([
        _candidate([
          {'text': 'Hel'},
        ], finishReason: null),
      ]),
    );

    await expectLater(
      provider.stream(textRequest()).drain<void>(),
      throwsA(_code(SeiseiErrorCode.network)),
    );
  });

  test('should report a missing API key as unauthorized', () async {
    final provider = GeminiProvider(model: 'gemini-test', apiKey: ' ');
    final request = GenerationRequest.text(
      'Hi',
      privacyPolicy: PrivacyPolicy.cloudAllowed,
    );
    final unauthorized = throwsA(
      isA<SeiseiException>().having(
        (error) => error.code,
        'code',
        SeiseiErrorCode.unauthorized,
      ),
    );

    expect((await provider.availability()).isAvailable, isFalse);
    await expectLater(provider.generate(request), unauthorized);
    await expectLater(provider.stream(request).drain<void>(), unauthorized);
  });

  test('should request and validate structured output', () async {
    const schema = ObjectSchema(
      name: 'Draft',
      required: {'title': StringSchema()},
      optional: {'tags': ListSchema(StringSchema())},
    );
    replies.add(
      _json(
        _candidate([
          {'text': '{"title":"Hello"}'},
        ]),
      ),
    );

    final response = await provider.generate(
      GenerationRequest<Map<String, Object?>>(
        prompt: 'Draft a post',
        schema: schema,
        decode: (raw) => Map<String, Object?>.from(raw! as Map),
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      ),
    );

    expect(response.value, {'title': 'Hello'});
    expect(bodies.single['generationConfig'], {
      'responseMimeType': 'application/json',
      'responseJsonSchema': schema.toJsonSchema(),
    });
  });

  test('should stream text deltas and structured output ops', () async {
    const schema = ObjectSchema(required: {'title': StringSchema()});
    replies.add(
      _sse([
        _candidate(
          [
            {'text': '{"title":"He'},
          ],
          finishReason: null,
        ),
        _candidate(
          [
            {'text': 'llo"}'},
          ],
          usage: {'promptTokenCount': 3, 'candidatesTokenCount': 4},
        ),
      ]),
    );

    final chunks = await provider
        .stream(
          GenerationRequest<Map<String, Object?>>(
            prompt: 'Title?',
            schema: schema,
            decode: (raw) => Map<String, Object?>.from(raw! as Map),
            privacyPolicy: PrivacyPolicy.cloudAllowed,
          ),
        )
        .toList();

    expect(requests.single.url.path, endsWith(':streamGenerateContent'));
    expect(requests.single.url.queryParameters, {'alt': 'sse'});
    expect(
      [for (final c in chunks) c.delta],
      [
        '{"title":"He',
        'llo"}',
        isNull,
      ],
    );
    expect(chunks.first.partialValue, {'title': 'He'});
    expect(chunks.first.outputOps, isNotEmpty);
    expect(chunks[1].outputOps, isNotEmpty);
    final last = chunks.last;
    expect(last.isDone, isTrue);
    expect(last.value, {'title': 'Hello'});
    expect(last.usage?.totalTokens, 7);
  });

  test(
    'should round-trip a function call with its thought signature',
    () async {
      const tool = ToolDefinition(
        name: 'get_weather',
        description: 'Weather for a city.',
        parameters: {
          'type': 'object',
          'properties': {
            'city': {'type': 'string'},
          },
        },
      );
      final call = {
        'functionCall': {
          'name': 'get_weather',
          'args': {'city': 'Pune'},
        },
        'thoughtSignature': 'sig',
      };
      // A signature has to go back in the part it came in.
      final said = [
        {'text': 'Let me look.'},
        {'text': '', 'thoughtSignature': 'text sig'},
      ];
      replies.add(
        _sse([
          _candidate([
            {'text': 'Let me '},
          ]),
          _candidate([
            {'text': 'look.'},
          ]),
          _candidate([said.last, call]),
        ]),
      );

      final last = await provider.stream(textRequest(tools: const [tool])).last;

      expect(last.finishReason, FinishReason.toolCalls);
      final toolCall = last.toolCalls.single;
      expect(toolCall.id, isNotEmpty);
      expect(toolCall.name, 'get_weather');
      expect(toolCall.arguments, {'city': 'Pune'});
      expect(bodies.single['tools'], [
        {
          'functionDeclarations': [
            {
              'name': 'get_weather',
              'description': 'Weather for a city.',
              'parametersJsonSchema': tool.parameters,
            },
          ],
        },
      ]);

      replies.add(
        _json(
          _candidate([
            {'text': 'Sunny.'},
          ]),
        ),
      );
      final reply = await provider.generate(
        GenerationRequest<String>.conversation(
          messages: [
            const GenerationMessage.user('Weather in Pune?'),
            GenerationMessage.assistant(toolCalls: [toolCall]),
            GenerationMessage.toolResult(
              ToolResult(
                callId: toolCall.id,
                name: 'get_weather',
                content: 'Sunny',
              ),
            ),
          ],
          tools: const [tool],
          decode: (raw) => raw! as String,
          privacyPolicy: PrivacyPolicy.cloudAllowed,
        ),
      );

      expect(reply.value, 'Sunny.');
      final contents = bodies.last['contents']! as List;
      expect(contents.sublist(1), [
        {
          'role': 'model',
          'parts': [...said, call],
        },
        {
          'role': 'user',
          'parts': [
            {
              'functionResponse': {
                'name': 'get_weather',
                'response': {'result': 'Sunny'},
              },
            },
          ],
        },
      ]);
    },
  );

  group('should map failures to Seisei error codes', () {
    Map<String, Object?> error(int code, String status, [List<Object?>? d]) => {
      'error': {
        'code': code,
        'message': 'nope',
        'status': status,
        'details': ?d,
      },
    };

    final cases = <(String, _Reply, Matcher)>[
      (
        'HTTP 401',
        _json(error(401, 'UNAUTHENTICATED'), status: 401),
        _code(SeiseiErrorCode.unauthorized),
      ),
      (
        'an invalid API key',
        _json(
          error(400, 'INVALID_ARGUMENT', [
            {'reason': 'API_KEY_INVALID'},
          ]),
          status: 400,
        ),
        _code(SeiseiErrorCode.unauthorized),
      ),
      (
        'HTTP 429 with RetryInfo',
        _json(
          error(429, 'RESOURCE_EXHAUSTED', [
            {'retryDelay': '37s'},
          ]),
          status: 429,
        ),
        isA<RateLimitedException>().having(
          (e) => e.retryAfter,
          'retryAfter',
          const Duration(seconds: 37),
        ),
      ),
      (
        'HTTP 402 for used-up credit',
        _json(error(402, 'FAILED_PRECONDITION'), status: 402),
        isA<RateLimitedException>().having((e) => e.isQuota, 'isQuota', isTrue),
      ),
      (
        'a malformed function call',
        _json(_candidate([], finishReason: 'MALFORMED_FUNCTION_CALL')),
        _code(SeiseiErrorCode.decodeFailed),
      ),
      (
        'thinking that used up MAX_TOKENS',
        _json(_candidate([], finishReason: 'MAX_TOKENS')),
        _code(SeiseiErrorCode.truncated),
      ),
      (
        'a reply without candidates',
        _json(const <String, Object?>{}),
        _code(SeiseiErrorCode.providerUnavailable),
      ),
      (
        'a safety finish reason',
        _json(_candidate([], finishReason: 'SAFETY')),
        _code(SeiseiErrorCode.refused),
      ),
      (
        'a blocked prompt',
        _json({
          'promptFeedback': {'blockReason': 'PROHIBITED_CONTENT'},
        }),
        _code(SeiseiErrorCode.refused),
      ),
      (
        'a reply cut off by MAX_TOKENS',
        _json(
          _candidate([
            {'text': '{"title":'},
          ], finishReason: 'MAX_TOKENS'),
        ),
        _code(SeiseiErrorCode.truncated),
      ),
    ];

    for (final (name, reply, matcher) in cases) {
      test(name, () async {
        replies.add(reply);
        await expectLater(
          provider.generate(
            GenerationRequest<Map<String, Object?>>(
              prompt: 'Hi',
              schema: const ObjectSchema(required: {'title': StringSchema()}),
              decode: (raw) => Map<String, Object?>.from(raw! as Map),
              privacyPolicy: PrivacyPolicy.cloudAllowed,
            ),
          ),
          throwsA(
            allOf(
              matcher,
              isA<SeiseiException>().having(
                (e) => e.message,
                'message',
                isNot(contains('test-key')),
              ),
            ),
          ),
        );
      });
    }

    test('HTTP 503 is retried', () async {
      provider = build(
        retry: const RetryPolicy(initialDelay: Duration.zero),
      );
      replies
        ..add(_json(error(503, 'UNAVAILABLE'), status: 503))
        ..add(
          _json(
            _candidate([
              {'text': 'Hi'},
            ]),
          ),
        );

      final response = await provider.generate(textRequest());

      expect(response.value, 'Hi');
      expect(requests, hasLength(2));
    });
  });
}

Matcher _code(SeiseiErrorCode code) =>
    isA<SeiseiException>().having((e) => e.code, 'code', code);
