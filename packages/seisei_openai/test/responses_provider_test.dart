@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

import 'support/fake_openai_server.dart';

const _schema = ObjectSchema(
  name: 'Answer',
  required: {'title': StringSchema()},
);

Map<String, Object?> _completed({Map<String, Object?>? incomplete}) => {
  'type': incomplete == null ? 'response.completed' : 'response.incomplete',
  'response': {
    'status': incomplete == null ? 'completed' : 'incomplete',
    'usage': {'input_tokens': 4, 'output_tokens': 6},
    'incomplete_details': ?incomplete,
  },
};

Map<String, Object?> _text(String delta) => {
  'type': 'response.output_text.delta',
  'delta': delta,
};

void main() {
  late FakeOpenAiServer server;
  late OpenAiResponsesProvider provider;

  setUp(() async {
    server = await FakeOpenAiServer.start();
    provider = OpenAiResponsesProvider(
      model: 'gpt-test',
      baseUrl: server.baseUrl,
      headersProvider: () => {'authorization': 'Bearer fresh'},
    );
  });

  tearDown(() async {
    provider.close();
    await server.close();
  });

  GenerationRequest<Map<String, Object?>> structured() =>
      GenerationRequest.structured(
        prompt: 'Name it',
        instructions: 'Be brief.',
        schema: _schema,
        fromJson: (json) => json,
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      );

  test('should stream structured output without storing it', () async {
    server.enqueue(
      SseReply([_text('{"title":'), _text('"Hi"}'), _completed()]),
    );

    final chunks = await provider.stream(structured()).toList();

    expect(chunks.last.value, {'title': 'Hi'});
    expect(chunks.last.usage?.totalTokens, 10);
    expect(chunks.last.finishReason, FinishReason.stop);
    final request = server.requests.single;
    expect(request.uri.path, '/v1/responses');
    expect(request.headers.value('authorization'), 'Bearer fresh');
    expect(request.body, containsPair('store', false));
    expect(request.body, containsPair('stream', true));
    expect(request.body, containsPair('instructions', 'Be brief.'));
    expect(
      (request.body['text']! as Map)['format'],
      containsPair('type', 'json_schema'),
    );
  });

  test('should send images as input_image parts', () async {
    server.enqueue(SseReply([_text('a cat'), _completed()]));
    final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]);

    await provider.generate(
      GenerationRequest<String>(
        prompt: 'What is this?',
        images: [GenerationImage.bytes(png)],
        decode: (raw) => raw! as String,
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      ),
    );

    expect(server.requests.single.body['input'], [
      {
        'role': 'user',
        'content': [
          {
            'type': 'input_image',
            'image_url': 'data:image/png;base64,iVBORw0KGgo=',
          },
          {'type': 'input_text', 'text': 'What is this?'},
        ],
      },
    ]);
  });

  test('should return tool calls and send their results back', () async {
    const reasoning = {
      'type': 'reasoning',
      'id': 'rs_1',
      'summary': <Object?>[],
      'encrypted_content': 'opaque',
    };
    const call = {
      'type': 'function_call',
      'id': 'fc_1',
      'call_id': 'call_1',
      'name': 'lookup',
      'arguments': '{"q":"x"}',
    };
    const tool = ToolDefinition(
      name: 'lookup',
      description: 'Looks things up.',
      parameters: {'type': 'object'},
    );
    final first = GenerationRequest<String>(
      prompt: 'Find x',
      decode: (raw) => raw as String? ?? '',
      tools: const [tool],
      privacyPolicy: PrivacyPolicy.cloudAllowed,
    );
    server
      ..enqueue(
        SseReply([
          const {'type': 'response.output_item.done', 'item': reasoning},
          const {
            'type': 'response.output_item.added',
            'item': {
              'type': 'function_call',
              'id': 'fc_1',
              'call_id': 'call_1',
              'name': 'lookup',
            },
          },
          const {
            'type': 'response.function_call_arguments.delta',
            'item_id': 'fc_1',
            'delta': '{"q":"x"}',
          },
          const {'type': 'response.output_item.done', 'item': call},
          _completed(),
        ]),
      )
      ..enqueue(SseReply([_text('done'), _completed()]));
    final called = await provider.generate(first);
    expect(called.hasValue, isFalse);
    expect(called.toolCalls.single.arguments, {'q': 'x'});

    final answer = await provider.generate(
      first.appending([
        GenerationMessage.assistant(toolCalls: called.toolCalls),
        const GenerationMessage.toolResult(
          ToolResult(callId: 'call_1', name: 'lookup', content: 'found'),
        ),
      ]),
    );
    expect(answer.value, 'done');
    final input = server.requests.last.body['input']! as List<Object?>;
    expect(input.skip(1), [
      reasoning,
      call,
      {'type': 'function_call_output', 'call_id': 'call_1', 'output': 'found'},
    ]);
  });

  test('should keep commentary apart from the answer', () async {
    Map<String, Object?> message(String event, String phase) => {
      'type': 'response.output_item.$event',
      'item': {
        'type': 'message',
        'id': phase,
        'role': 'assistant',
        'phase': phase,
        'content': <Object?>[],
      },
    };
    const call = {
      'type': 'function_call',
      'id': 'fc_1',
      'call_id': 'call_1',
      'name': 'lookup',
      'arguments': '{}',
    };
    server
      ..enqueue(
        SseReply([
          message('added', 'commentary'),
          {..._text('Working on it.'), 'item_id': 'commentary'},
          message('done', 'commentary'),
          message('added', 'final_answer'),
          {..._text('{"title":"Hi"}'), 'item_id': 'final_answer'},
          _completed(),
        ]),
      )
      ..enqueue(
        SseReply([
          message('done', 'commentary'),
          const {'type': 'response.output_item.done', 'item': call},
          _completed(),
        ]),
      )
      ..enqueue(SseReply([_text('{"title":"Hi"}'), _completed()]));

    final chunks = await provider.stream(structured()).toList();
    expect(chunks.last.value, {'title': 'Hi'});

    // The phase goes back with the reply it labels.
    final request = structured();
    final called = await provider.generate(request);
    await provider.generate(
      request.appending([
        GenerationMessage.assistant(toolCalls: called.toolCalls),
        const GenerationMessage.toolResult(
          ToolResult(callId: 'call_1', name: 'lookup', content: 'found'),
        ),
      ]),
    );
    final input = server.requests.last.body['input']! as List<Object?>;
    expect(input[1], message('done', 'commentary')['item']);
    expect(input[2], call);
  });

  test('should not use a tool call the content filter cut off', () async {
    server.enqueue(
      SseReply([
        const {
          'type': 'response.output_item.done',
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'lookup',
            'arguments': '{"q":',
          },
        },
        _completed(incomplete: {'reason': 'content_filter'}),
      ]),
    );

    await expectLater(
      provider.generate(structured()),
      throwsSeiseiError(SeiseiErrorCode.refused),
    );
  });

  test('should fail when the stream ends before completing', () async {
    server.enqueue(SseReply([_text('{"title":"Hi"}')]));

    await expectLater(
      provider.generate(structured()),
      throwsSeiseiError(SeiseiErrorCode.network),
    );
  });

  test('should not retry when the ChatGPT plan limit is reached', () async {
    final limited = OpenAiResponsesProvider(
      model: 'gpt-test',
      baseUrl: server.baseUrl,
      retry: const RetryPolicy(initialDelay: Duration.zero),
    );
    addTearDown(limited.close);
    server.enqueue(
      const JsonReply({
        'error': {
          'code': OpenAiResponsesProvider.planUsageLimitCode,
          'message': 'Limit reached.',
        },
      }, statusCode: 429),
    );

    final error = await limited
        .generate(structured())
        .then<Object?>((_) => null, onError: (Object e) => e);

    expect(error, isA<RateLimitedException>());
    final source = (error! as RateLimitedException).source;
    expect(
      (source! as OpenAiApiError).code,
      OpenAiResponsesProvider.planUsageLimitCode,
    );
    expect(server.requests, hasLength(1));
  });

  test('should fail when the response fails mid-stream', () async {
    server.enqueue(
      SseReply([
        _text('{"ti'),
        const {
          'type': 'response.failed',
          'response': {
            'error': {
              'code': OpenAiResponsesProvider.planUsageUnavailableCode,
              'message': 'Plan unavailable.',
            },
          },
        },
      ]),
    );

    await expectLater(
      provider.generate(structured()),
      throwsSeiseiError(SeiseiErrorCode.providerUnavailable),
    );

    for (final (event, code) in [
      (
        {
          'type': 'error',
          'error': {'code': 'context_length_exceeded', 'message': 'Long.'},
        },
        SeiseiErrorCode.contextLengthExceeded,
      ),
      (
        {'type': 'error', 'code': 'rate_limit_exceeded', 'message': 'Slow.'},
        SeiseiErrorCode.rateLimited,
      ),
      for (final (reason, code) in [
        ('invalid_prompt', SeiseiErrorCode.invalidRequest),
        ('image_too_large', SeiseiErrorCode.invalidRequest),
        ('data_residency_mismatch', SeiseiErrorCode.invalidRequest),
        ('image_content_policy_violation', SeiseiErrorCode.refused),
        ('subscription_sharing_invalid_user', SeiseiErrorCode.unauthorized),
        ('vector_store_timeout', SeiseiErrorCode.providerUnavailable),
      ])
        (
          {
            'type': 'response.failed',
            'response': {
              'error': {'code': reason, 'message': 'No.'},
            },
          },
          code,
        ),
    ]) {
      server.enqueue(SseReply([event]));
      await expectLater(
        provider.generate(structured()),
        throwsSeiseiError(code),
      );
    }
  });

  test('should leave out what a ChatGPT plan rejects', () {
    final plan = OpenAiResponsesProvider(model: 'm', usesChatGptPlan: true);
    addTearDown(plan.close);
    final request = GenerationRequest<String>.conversation(
      messages: const [
        GenerationMessage.system('Be kind.'),
        GenerationMessage.user('Hi'),
      ],
      options: const GenerationOptions(temperature: 0, maxOutputTokens: 9),
      decode: (raw) => '$raw',
    );

    final body = plan.requestBody(request);

    expect(body.keys, isNot(contains('temperature')));
    expect(body.keys, isNot(contains('max_output_tokens')));
    expect((body['input']! as List).first, {
      'role': 'developer',
      'content': 'Be kind.',
    });
    expect(provider.requestBody(request), containsPair('temperature', 0));
  });

  test('should report truncation when the output limit cuts JSON', () async {
    server.enqueue(
      SseReply([
        _text('{"title":"H'),
        _completed(incomplete: {'reason': 'max_output_tokens'}),
      ]),
    );

    await expectLater(
      provider.generate(structured()),
      throwsSeiseiError(SeiseiErrorCode.truncated),
    );
  });

  test('should refuse requests that must stay on the device', () async {
    await expectLater(
      provider.generate(
        GenerationRequest<String>(prompt: 'Hi', decode: (raw) => '$raw'),
      ),
      throwsA(isA<PrivacyPolicyRejectedException>()),
    );
  });
}
