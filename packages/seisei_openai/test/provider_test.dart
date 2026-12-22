@TestOn('vm')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

import 'support/fake_openai_server.dart';

const _draftSchema = ObjectSchema(
  name: 'Draft',
  required: {'title': StringSchema()},
  optional: {'tags': ListSchema(StringSchema())},
);

GenerationRequest<String> _textRequest({
  PrivacyPolicy privacyPolicy = PrivacyPolicy.cloudAllowed,
  Map<String, Object?> metadata = const {},
  List<ToolDefinition> tools = const [],
  String? instructions,
}) {
  return GenerationRequest<String>(
    prompt: 'Say hi',
    instructions: instructions,
    decode: (raw) => raw as String? ?? '',
    privacyPolicy: privacyPolicy,
    metadata: metadata,
    tools: tools,
  );
}

GenerationRequest<Map<String, Object?>> _draftRequest() {
  return GenerationRequest<Map<String, Object?>>(
    prompt: 'Draft a post',
    decode: (raw) => Map<String, Object?>.from(raw! as Map),
    privacyPolicy: PrivacyPolicy.cloudAllowed,
    schema: _draftSchema,
  );
}

void main() {
  test('should name the output limit as each server expects', () async {
    for (final (baseUrl, field, name) in [
      ('https://eu.api.openai.com/v1', null, 'max_completion_tokens'),
      (
        'https://a.services.ai.azure.com/openai/v1',
        null,
        'max_completion_tokens',
      ),
      (
        'https://a.openai.azure.com/openai/deployments/b',
        null,
        'max_tokens',
      ),
      ('http://localhost:11434/v1', null, 'max_tokens'),
      ('http://localhost:11434/v1', 'num_predict', 'num_predict'),
    ]) {
      late Map<String, Object?> body;
      final provider = OpenAiCompatibleProvider(
        model: 'm',
        baseUrl: Uri.parse(baseUrl),
        outputLimitField: field,
        httpClient: MockClient((request) async {
          body = jsonDecode(request.body) as Map<String, Object?>;
          return http.Response(jsonEncode(completionBody(content: 'Hi')), 200);
        }),
      );
      await provider.generate(
        GenerationRequest.text(
          'Hi',
          options: const GenerationOptions(maxOutputTokens: 9),
          privacyPolicy: PrivacyPolicy.cloudAllowed,
        ),
      );
      expect(body, containsPair(name, 9), reason: baseUrl);
    }
  });

  late FakeOpenAiServer server;
  late OpenAiCompatibleProvider provider;

  setUp(() async {
    server = await FakeOpenAiServer.start();
    provider = OpenAiCompatibleProvider(
      model: 'test-model',
      baseUrl: server.baseUrl,
      apiKey: 'sk-test',
    );
  });

  tearDown(() async {
    provider.close();
    await server.close();
  });

  group('availability', () {
    test('should report cloud capabilities and never on-device', () async {
      final custom = OpenAiCompatibleProvider(
        model: 'm',
        capabilities: {
          ModelCapability.structuredGeneration,
          ModelCapability.onDeviceInference,
        },
      );
      addTearDown(custom.close);

      final defaults = await provider.availability();
      final customAvailability = await custom.availability();

      expect(defaults.isAvailable, isTrue);
      expect(defaults.capabilities, {
        ModelCapability.structuredGeneration,
        ModelCapability.streaming,
        ModelCapability.toolCalling,
        ModelCapability.multiTurn,
        ModelCapability.stopSequences,
        ModelCapability.seed,
        ModelCapability.imageInput,
      });
      expect(customAvailability.capabilities, {
        ModelCapability.structuredGeneration,
      });
    });

    test('should be unavailable without a model', () async {
      final unconfigured = OpenAiCompatibleProvider(model: ' ');
      addTearDown(unconfigured.close);

      final availability = await unconfigured.availability();

      expect(availability.isAvailable, isFalse);
      expect(availability.reason, contains('No model'));
    });

    test('should be unavailable with a relative base URL', () async {
      final relative = OpenAiCompatibleProvider(
        model: 'm',
        baseUrl: Uri.parse('v1'),
      );
      addTearDown(relative.close);

      expect((await relative.availability()).isAvailable, isFalse);
    });
  });

  group('privacy', () {
    for (final policy in [
      PrivacyPolicy.onDeviceOnly,
      PrivacyPolicy.onDevicePreferred,
    ]) {
      test('should reject $policy without sending a request', () async {
        await expectLater(
          provider.generate(_textRequest(privacyPolicy: policy)),
          throwsA(
            isA<PrivacyPolicyRejectedException>()
                .having((error) => error.policy, 'policy', policy)
                .having((error) => error.providerId, 'providerId', provider.id),
          ),
        );
        await expectLater(
          provider.stream(_textRequest(privacyPolicy: policy)).toList(),
          throwsA(isA<PrivacyPolicyRejectedException>()),
        );
        expect(server.requests, isEmpty);
      });
    }
  });

  group('generate', () {
    test('should send the chat completions request', () async {
      final custom = OpenAiCompatibleProvider(
        model: 'test-model',
        baseUrl: server.baseUrl,
        headers: {'api-key': 'azure-key'},
        queryParameters: {'api-version': '2024-10-21'},
      );
      addTearDown(custom.close);
      server.enqueue(JsonReply(completionBody(content: 'hi')));

      await custom.generate(
        _textRequest(
          instructions: 'Be brief.',
          metadata: {
            OpenAiCompatibleProvider.requestOptionsMetadataKey: {
              'temperature': 0,
              'model': 'ignored',
            },
          },
        ),
      );

      final request = server.requests.single;
      expect(request.method, 'POST');
      expect(request.uri.path, '/v1/chat/completions');
      expect(request.uri.queryParameters, {'api-version': '2024-10-21'});
      expect(request.headers.value('api-key'), 'azure-key');
      expect(request.headers.value('authorization'), isNull);
      expect(request.body, {
        'temperature': 0,
        'model': 'test-model',
        'messages': [
          {'role': 'system', 'content': 'Be brief.'},
          {'role': 'user', 'content': 'Say hi'},
        ],
        'stream': false,
      });
    });

    test('should send images as image_url parts', () async {
      server.enqueue(JsonReply(completionBody(content: 'a cat')));
      final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]);

      await provider.generate(
        GenerationRequest<String>(
          prompt: 'What is this?',
          images: [
            GenerationImage.bytes(png),
            GenerationImage.url(Uri.parse('https://a.test/cat.jpg')),
          ],
          decode: (raw) => raw! as String,
          privacyPolicy: PrivacyPolicy.cloudAllowed,
        ),
      );

      expect(server.requests.single.body['messages'], [
        {
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/png;base64,iVBORw0KGgo='},
            },
            {
              'type': 'image_url',
              'image_url': {'url': 'https://a.test/cat.jpg'},
            },
            {'type': 'text', 'text': 'What is this?'},
          ],
        },
      ]);
    });

    test('should send the API key as a bearer token', () async {
      server.enqueue(JsonReply(completionBody(content: 'hi')));

      await provider.generate(_textRequest());

      expect(
        server.requests.single.headers.value('authorization'),
        'Bearer sk-test',
      );
    });

    test('should decode reply text without a schema', () async {
      server.enqueue(JsonReply(completionBody(content: 'Hello!')));

      final response = await provider.generate(_textRequest());

      expect(response.value, 'Hello!');
      expect(response.providerId, 'openai_compatible');
      final completion = response.rawValue! as OpenAiCompletion;
      expect(completion.content, 'Hello!');
      expect(completion.model, 'test-model');
      expect(
        response.metadata[OpenAiCompatibleProvider.finishReasonMetadataKey],
        'stop',
      );
      expect(
        response.metadata[OpenAiCompatibleProvider.usageMetadataKey],
        containsPair('total_tokens', 8),
      );
    });

    test('should send a strict schema and validate the reply', () async {
      server.enqueue(
        JsonReply(completionBody(content: '{"title":"Hi","tags":null}')),
      );

      final response = await provider.generate(_draftRequest());

      expect(response.value, {'title': 'Hi'});
      final format =
          server.requests.single.body['response_format']!
              as Map<String, Object?>;
      expect(format['type'], 'json_schema');
      expect(format['json_schema'], containsPair('name', 'Draft'));
      expect(format['json_schema'], containsPair('strict', true));
    });

    test('should fail decoding when the reply breaks the schema', () async {
      server.enqueue(JsonReply(completionBody(content: '{"tags":[]}')));

      await expectLater(
        provider.generate(_draftRequest()),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.message,
            'message',
            contains('/title: field.required'),
          ),
        ),
      );
    });

    test('should fail decoding when the reply is not JSON', () async {
      server.enqueue(JsonReply(completionBody(content: 'Sure! Here it is')));

      await expectLater(
        provider.generate(_draftRequest()),
        throwsSeiseiError(SeiseiErrorCode.decodeFailed),
      );
    });

    test('should send tools and return requested tool calls', () async {
      server.enqueue(
        JsonReply(
          completionBody(
            finishReason: 'tool_calls',
            toolCalls: [
              {
                'id': 'call_1',
                'type': 'function',
                'function': {
                  'name': 'lookup_weather',
                  'arguments': '{"city":"Pune"}',
                },
              },
            ],
          ),
        ),
      );

      final response = await provider.generate(
        _textRequest(
          tools: const [
            ToolDefinition(
              name: 'lookup_weather',
              description: 'Looks up the weather.',
              parameters: {
                'type': 'object',
                'properties': {
                  'city': {'type': 'string'},
                },
                'required': ['city'],
              },
            ),
            ToolDefinition(name: 'refresh', description: 'Refreshes.'),
          ],
        ),
      );

      expect(server.requests.single.body['tools'], [
        {
          'type': 'function',
          'function': {
            'name': 'lookup_weather',
            'description': 'Looks up the weather.',
            'parameters': {
              'type': 'object',
              'properties': {
                'city': {'type': 'string'},
              },
              'required': ['city'],
            },
          },
        },
        {
          'type': 'function',
          'function': {
            'name': 'refresh',
            'description': 'Refreshes.',
            'parameters': {'type': 'object', 'properties': <String, Object?>{}},
          },
        },
      ]);
      expect(response.hasValue, isFalse);
      final calls = response.toolCalls;
      expect(calls.single.id, 'call_1');
      expect(calls.single.name, 'lookup_weather');
      expect(calls.single.arguments, {'city': 'Pune'});
    });

    test('should send the conversation and typed options', () async {
      server.enqueue(JsonReply(completionBody(content: 'Done.')));

      await provider.generate(
        GenerationRequest<String>.conversation(
          messages: const [
            GenerationMessage.user('Weather?'),
            GenerationMessage.assistant(
              toolCalls: [
                ToolCall(
                  id: 'call_1',
                  name: 'lookup_weather',
                  arguments: {'city': 'Pune'},
                ),
              ],
            ),
            GenerationMessage.toolResult(
              ToolResult(
                callId: 'call_1',
                name: 'lookup_weather',
                content: {'sky': 'sun'},
              ),
            ),
          ],
          decode: (raw) => raw! as String,
          instructions: 'Be brief.',
          privacyPolicy: PrivacyPolicy.cloudAllowed,
          options: const GenerationOptions(
            temperature: 0.2,
            maxOutputTokens: 100,
            stopSequences: ['END'],
            seed: 7,
          ),
        ),
      );

      final body = server.requests.single.body;
      expect(body['messages'], [
        {'role': 'system', 'content': 'Be brief.'},
        {'role': 'user', 'content': 'Weather?'},
        {
          'role': 'assistant',
          'content': null,
          'tool_calls': [
            {
              'id': 'call_1',
              'type': 'function',
              'function': {
                'name': 'lookup_weather',
                'arguments': '{"city":"Pune"}',
              },
            },
          ],
        },
        {'role': 'tool', 'tool_call_id': 'call_1', 'content': '{"sky":"sun"}'},
      ]);
      expect(body['temperature'], 0.2);
      expect(body['max_tokens'], 100);
      expect(body['stop'], ['END']);
      expect(body['seed'], 7);
    });

    test('should reject tools when tool calling is not supported', () async {
      final noTools = OpenAiCompatibleProvider(
        model: 'm',
        baseUrl: server.baseUrl,
        capabilities: {ModelCapability.structuredGeneration},
      );
      addTearDown(noTools.close);

      await expectLater(
        noTools.generate(
          _textRequest(
            tools: const [ToolDefinition(name: 'a', description: 'b')],
          ),
        ),
        throwsA(
          isA<UnsupportedCapabilityException>().having(
            (error) => error.unsupportedCapabilities,
            'unsupported',
            {ModelCapability.toolCalling},
          ),
        ),
      );
      expect(server.requests, isEmpty);
    });

    test('should report HTTP errors as provider unavailable', () async {
      server.enqueue(
        const JsonReply({
          'error': {'message': 'The server is overloaded.'},
        }, statusCode: 503),
      );

      await expectLater(
        provider.generate(_textRequest()),
        throwsA(
          isA<SeiseiException>()
              .having(
                (error) => error.code,
                'code',
                SeiseiErrorCode.providerUnavailable,
              )
              .having(
                (error) => error.message,
                'message',
                allOf(contains('503'), contains('overloaded')),
              ),
        ),
      );
    });

    test('should report unreachable servers as a network failure', () async {
      final baseUrl = server.baseUrl;
      await server.close();
      final offline = OpenAiCompatibleProvider(model: 'm', baseUrl: baseUrl);
      addTearDown(offline.close);

      await expectLater(
        offline.generate(_textRequest()),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.code,
            'code',
            SeiseiErrorCode.network,
          ),
        ),
      );
    });

    test('should let a router fall back past a failing endpoint', () async {
      server
        ..enqueue(const JsonReply({'error': 'overloaded'}, statusCode: 503))
        ..enqueue(JsonReply(completionBody(content: 'from backup')));
      final backup = OpenAiCompatibleProvider(
        model: 'backup',
        baseUrl: server.baseUrl,
        id: 'backup',
      );
      addTearDown(backup.close);

      final response = await SeiseiRouter([
        provider,
        backup,
      ]).generate(_textRequest());

      expect(response.providerId, 'backup');
      expect(response.value, 'from backup');
    });

    test(
      'should serve on-device-preferred requests when a router allows cloud '
      'fallback',
      () async {
        server.enqueue(JsonReply(completionBody(content: 'from cloud')));
        const router = _OnDeviceFirst(allowCloudFallback: true);

        final response = await router
            .build(provider)
            .generate(
              _textRequest(privacyPolicy: PrivacyPolicy.onDevicePreferred),
            );

        expect(response.providerId, provider.id);
        expect(response.value, 'from cloud');
      },
    );

    test(
      'should keep on-device-preferred requests off the network by default',
      () async {
        const router = _OnDeviceFirst(allowCloudFallback: false);

        await expectLater(
          router
              .build(provider)
              .generate(
                _textRequest(privacyPolicy: PrivacyPolicy.onDevicePreferred),
              ),
          throwsA(isA<PrivacyPolicyRejectedException>()),
        );
        expect(server.requests, isEmpty);
      },
    );
  });

  group('stream', () {
    test('should stream text deltas and a terminal value', () async {
      server.enqueue(
        SseReply([
          chunkBody(content: 'Hel'),
          chunkBody(content: 'lo'),
          chunkBody(finishReason: 'stop'),
          '[DONE]',
        ]),
      );

      final chunks = await provider.stream(_textRequest()).toList();

      expect(server.requests.single.body['stream'], isTrue);
      expect(chunks.map((chunk) => chunk.delta), ['Hel', 'lo', null]);
      expect(chunks.last.isDone, isTrue);
      expect(chunks.last.value, 'Hello');
      final completion = chunks.last.rawValue! as OpenAiCompletion;
      expect(completion.finishReason, 'stop');
      expect(chunks.first.outputOps, isEmpty);
    });

    test('should stream output ops and partial values', () async {
      server.enqueue(
        SseReply([
          chunkBody(content: '{"title":"He'),
          chunkBody(content: 'llo","tags":["a"'),
          chunkBody(content: ']}'),
          '[DONE]',
        ]),
      );

      final chunks = await provider.stream(_draftRequest()).toList();

      expect(chunks[0].outputOps, [
        ValueOp.add('/title', 'He'),
      ]);
      expect(chunks[0].partialValue, {'title': 'He'});
      expect(chunks[1].outputOps, [
        ValueOp.replace('/title', 'Hello'),
        ValueOp.add('/tags', ['a']),
      ]);
      expect(chunks[2].outputOps, isEmpty);
      expect(chunks.last.isDone, isTrue);
      expect(chunks.last.value, {
        'title': 'Hello',
        'tags': ['a'],
      });
    });

    test('keeps previews during a long pause before a field value', () async {
      server.enqueue(
        SseReply([
          chunkBody(content: '{"title":"Hi","tags":'),
          chunkBody(content: ' ' * 128),
          chunkBody(content: '["ok"]}'),
          '[DONE]',
        ]),
      );
      final chunks = await provider.stream(_draftRequest()).toList();
      expect(chunks[1].partialValue, {'title': 'Hi'});
      expect(chunks[1].outputOps, isEmpty);
      expect(chunks.last.value, {
        'title': 'Hi',
        'tags': ['ok'],
      });
    });

    test('never promotes a repaired preview to a terminal value', () async {
      server.enqueue(SseReply([chunkBody(content: '{"title":"Hi'), '[DONE]']));
      await expectLater(
        provider.stream(_draftRequest()).toList(),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.code,
            'code',
            SeiseiErrorCode.decodeFailed,
          ),
        ),
      );
    });

    test('should assemble streamed tool calls', () async {
      server.enqueue(
        SseReply([
          chunkBody(
            toolCalls: [
              {
                'index': 0,
                'id': 'call_1',
                'type': 'function',
                'function': {'name': 'lookup_weather', 'arguments': ''},
              },
            ],
          ),
          chunkBody(
            toolCalls: [
              {
                'index': 0,
                'function': {'arguments': '{"city":'},
              },
            ],
          ),
          chunkBody(
            toolCalls: [
              {
                'index': 0,
                'function': {'arguments': '"Pune"}'},
              },
            ],
            finishReason: 'tool_calls',
          ),
          '[DONE]',
        ]),
      );

      final chunks = await provider.stream(_textRequest()).toList();

      expect(chunks.last.toolCalls, [
        const ToolCall(
          id: 'call_1',
          name: 'lookup_weather',
          arguments: {'city': 'Pune'},
        ),
      ]);
      expect(chunks.last.value, isNull);
      final completion = chunks.last.rawValue! as OpenAiCompletion;
      expect(completion.finishReason, 'tool_calls');
      expect(completion.content, isNull);
      expect(completion.toolCalls.single.name, 'lookup_weather');
      expect(completion.toolCalls.single.arguments, {'city': 'Pune'});
    });

    test('should finish when the stream ends without [DONE]', () async {
      server.enqueue(
        SseReply([chunkBody(content: 'ok', finishReason: 'stop')]),
      );

      final chunks = await provider.stream(_textRequest()).toList();

      expect(chunks.last.isDone, isTrue);
      expect(chunks.last.value, 'ok');
    });

    test('should fail when the stream is cut off', () async {
      server.enqueue(SseReply([chunkBody(content: 'Hel')]));

      await expectLater(
        provider.stream(_textRequest()).drain<void>(),
        throwsSeiseiError(SeiseiErrorCode.network),
      );
    });

    test('should surface error events', () async {
      server.enqueue(
        SseReply([
          chunkBody(content: 'par'),
          {
            'error': {'message': 'model crashed'},
          },
        ]),
      );

      await expectLater(
        provider.stream(_textRequest()).toList(),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.message,
            'message',
            contains('model crashed'),
          ),
        ),
      );
    });

    test('should report HTTP errors before streaming', () async {
      server.enqueue(const JsonReply({'error': 'nope'}, statusCode: 404));

      await expectLater(
        provider.stream(_textRequest()).toList(),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.message,
            'message',
            contains('404'),
          ),
        ),
      );
    });

    test('should require streaming support', () async {
      final noStreaming = OpenAiCompatibleProvider(
        model: 'm',
        baseUrl: server.baseUrl,
        capabilities: {ModelCapability.structuredGeneration},
      );
      addTearDown(noStreaming.close);

      await expectLater(
        noStreaming.stream(_textRequest()).toList(),
        throwsA(isA<UnsupportedCapabilityException>()),
      );
    });
  });
}

/// Builds the on-device-first route with an unavailable on-device provider.
final class _OnDeviceFirst {
  const _OnDeviceFirst({required this.allowCloudFallback});

  final bool allowCloudFallback;

  SeiseiRouter build(SeiseiProvider cloud) {
    return SeiseiRouter([
      _UnavailableOnDeviceProvider(),
      cloud,
    ], allowCloudFallback: allowCloudFallback);
  }
}

final class _UnavailableOnDeviceProvider implements SeiseiProvider {
  @override
  String get id => 'on-device';

  @override
  Future<ProviderAvailability> availability() async {
    return const ProviderAvailability.unavailable('Model is not ready.');
  }

  @override
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request) {
    throw UnimplementedError();
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) {
    throw UnimplementedError();
  }
}
