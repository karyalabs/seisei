import 'dart:async';
import 'dart:convert';

import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

const _city = ObjectSchema(name: 'City', required: {'city': StringSchema()});

final _weather = Tool<String, String>(
  name: 'weather',
  description: 'Current weather in a city.',
  input: _city,
  decode: (json) => json['city']! as String,
  effect: Effect.read,
  handler: (city) => 'sunny in $city',
);

final _saved = <String>[];
final _save = Tool<String, String>(
  name: 'save',
  description: 'Saves a note.',
  input: _city,
  decode: (json) => json['city']! as String,
  effect: Effect.write,
  handler: (city) {
    _saved.add(city);
    return 'saved';
  },
);

GenerationRequest<String> _request() => GenerationRequest<String>(
  prompt: 'Weather in Pune?',
  decode: (raw) => raw! as String,
);

ToolCall _call(String id, String tool, [String city = 'Pune']) =>
    ToolCall(id: id, name: tool, arguments: {'city': city});

void main() {
  setUp(_saved.clear);

  test(
    'should run read tools at once and wait for approval on writes',
    () async {
      final run = SeiseiClient(
        provider: ScriptedProvider(
          id: 'model',
          replies: [
            ScriptedReply.toolCalls([
              _call('a', 'weather'),
              _call('b', 'save'),
            ]),
            const ScriptedReply.value('Done.', deltas: ['Do', 'ne.']),
          ],
        ),
      ).run(_request(), tools: [_weather, _save]);

      await for (final event in run.events) {
        if (event is ApprovalNeeded) {
          expect(_saved, isEmpty);
          run.decide(event.call.id, const ApprovalDecision.approve());
        }
      }

      expect(await run.result, 'Done.');
      expect(_saved, ['Pune']);
      expect(run.log.events.map((e) => e.type), [
        'step_finished',
        'tool_requested',
        'tool_finished',
        'tool_requested',
        'approval_needed',
        'approval_decided',
        'tool_finished',
        'text_delta',
        'text_delta',
        'step_finished',
        'run_finished',
      ]);
    },
  );

  test('should tell the model about denied calls and bad arguments', () async {
    final provider = ScriptedProvider(
      id: 'model',
      replies: [
        ScriptedReply.toolCalls([
          _call('a', 'save'),
          const ToolCall(id: 'b', name: 'weather'),
        ]),
        const ScriptedReply.value('Okay.'),
      ],
    );
    final run = SeiseiClient(provider: provider).run(
      _request(),
      tools: [_weather, _save],
      approval: const ApprovalPolicy(deny: {Effect.write}),
    );

    expect(await run.result, 'Okay.');
    expect(_saved, isEmpty);
    final results = provider.requests.last.messages
        .map((m) => m.toolResult)
        .nonNulls;
    expect(results.map((r) => r.isError), [true, true]);
  });

  test('should fail at the step limit and when cancelled', () async {
    final looping = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: [
          ScriptedReply.toolCalls([_call('a', 'weather')]),
          ScriptedReply.toolCalls([_call('b', 'weather')]),
        ],
      ),
    ).run(_request(), tools: [_weather], maxSteps: 2);
    await expectLater(
      looping.result,
      throwsA(
        isA<SeiseiException>().having(
          (e) => e.code,
          'code',
          SeiseiErrorCode.toolStepLimitExceeded,
        ),
      ),
    );

    final waiting = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: [
          ScriptedReply.toolCalls([_call('a', 'save')]),
        ],
      ),
    ).run(_request(), tools: [_save]);
    await waiting.events.firstWhere((e) => e is ApprovalNeeded);
    waiting.cancel();
    await expectLater(
      waiting.result,
      throwsA(
        isA<SeiseiException>().having(
          (e) => e.code,
          'code',
          SeiseiErrorCode.cancelled,
        ),
      ),
    );
    expect(_saved, isEmpty);
    expect(waiting.log.events.last, isA<RunFailed>());
  });

  test('should survive errors thrown by tools and decoders', () async {
    final run =
        SeiseiClient(
          provider: ScriptedProvider(
            id: 'model',
            replies: [
              ScriptedReply.toolCalls([_call('a', 'broken')]),
              const ScriptedReply.value(42),
            ],
          ),
        ).run(
          _request(),
          tools: [
            Tool.json(
              name: 'broken',
              description: 'Throws an Error, not an Exception.',
              effect: Effect.read,
              handler: (_) => throw StateError('bug'),
            ),
          ],
        );

    await expectLater(
      run.result,
      throwsSeiseiError(SeiseiErrorCode.decodeFailed),
    );
    final result = run.log.events.whereType<ToolFinished>().single.result;
    expect(result.isError, isTrue);
    expect(result.contentText, contains('bug'));
  });

  test('should round-trip a run log through JSON', () async {
    final run = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: [
          ScriptedReply.toolCalls([_call('a', 'weather')]),
          const ScriptedReply.value('Sunny.', deltas: ['Sunny.']),
        ],
      ),
    ).run(_request(), tools: [_weather]);
    await run.result;

    final log = RunLog([
      ...run.log.events,
      OutputPatch(step: 2, ops: [ValueOp.add('/tags/-', 'a/b')]),
    ]);
    final json = jsonDecode(jsonEncode(log.toJson())) as Map<String, Object?>;
    expect(json['version'], 2);
    expect(RunLog.fromJson(json), log);
    expect(
      () => RunLog.fromJson({...json, 'version': 1}),
      throwsA(
        isA<DecodeException>().having(
          (e) => e.code,
          'code',
          ResultCode.unsupportedVersion,
        ),
      ),
    );
    expect(
      () => RunEvent.fromJson(const {'type': 'surprise'}),
      throwsA(isA<DecodeException>().having((e) => e.path, 'path', '/type')),
    );
  });

  test('should not start a tool once the run is cancelled', () async {
    // The text and the call arrive together, so the app cancels in between.
    final run = SeiseiClient(
      provider: _OneChunkProvider(
        GenerationChunk(
          providerId: 'model',
          delta: 'Saving.',
          toolCalls: [_call('b', 'save')],
          isDone: true,
        ),
      ),
    ).run(_request(), tools: [_save], approval: ApprovalPolicy.allowAll);
    run.events.listen((event) {
      if (event is TextDelta) run.cancel();
    });

    await expectLater(run.result, throwsSeiseiError(SeiseiErrorCode.cancelled));
    expect(_saved, isEmpty);
  });

  test('should end at once when cancelled during a stuck tool', () async {
    final started = Completer<void>();
    final run =
        SeiseiClient(
          provider: ScriptedProvider(
            id: 'model',
            replies: [
              ScriptedReply.toolCalls([_call('a', 'stuck')]),
            ],
          ),
        ).run(
          _request(),
          tools: [
            Tool.json(
              name: 'stuck',
              description: 'Never returns.',
              effect: Effect.read,
              handler: (_) {
                started.complete();
                return Completer<Object?>().future;
              },
            ),
          ],
        );
    await started.future;
    run.cancel();

    await expectLater(run.result, throwsSeiseiError(SeiseiErrorCode.cancelled));
    expect(run.decide('a', const ApprovalDecision.approve()), isFalse);
  });

  test('should not run tool calls from a reply that was cut off', () async {
    final run = SeiseiClient(
      provider: _OneChunkProvider(
        GenerationChunk(
          providerId: 'model',
          toolCalls: [_call('b', 'save')],
          finishReason: FinishReason.length,
          usage: const GenerationUsage(inputTokens: 5, outputTokens: 9),
          isDone: true,
        ),
      ),
    ).run(_request(), tools: [_save], approval: ApprovalPolicy.allowAll);

    await expectLater(run.result, throwsSeiseiError(SeiseiErrorCode.truncated));
    expect(_saved, isEmpty);
    final step = run.log.events.whereType<StepFinished>().single;
    expect(step.finishReason, FinishReason.length);
    expect(step.usage?.outputTokens, 9);
    expect(RunLog.fromJson(run.log.toJson()), run.log);
  });

  test('should tell the model when a tool returns something that is not '
      'JSON', () async {
    final result = await Tool.json(
      name: 'now',
      description: 'The time.',
      effect: Effect.read,
      handler: (_) => DateTime(2026),
    ).invoke(_call('a', 'now'));

    expect(result.isError, isTrue);
  });

  test('should not start the next tool when cancelled after one', () async {
    final run =
        SeiseiClient(
          provider: ScriptedProvider(
            id: 'model',
            replies: [
              ScriptedReply.toolCalls([
                _call('a', 'weather'),
                _call('b', 'save'),
              ]),
            ],
          ),
        ).run(
          _request(),
          tools: [_weather, _save],
          approval: ApprovalPolicy.allowAll,
        );
    run.events.listen((event) {
      if (event is ToolFinished) run.cancel();
    });

    await expectLater(run.result, throwsSeiseiError(SeiseiErrorCode.cancelled));
    expect(_saved, isEmpty);
  });

  test('should run when the app only knows the result as Object?', () async {
    Future<Object?> follow(Run<Object?> run) => run.result;
    final client = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: const [ScriptedReply.value('Hi.')],
      ),
    );

    // Dart infers Run<Object?> here, around a request for a String.
    expect(await follow(client.run(GenerationRequest.text('Hi'))), 'Hi.');
  });

  test('should send bad arguments back without asking for approval', () async {
    final run = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: const [
          ScriptedReply.toolCalls([
            ToolCall(id: 'a', name: 'save', arguments: {'town': 'Pune'}),
          ]),
          ScriptedReply.value('Sorry.'),
        ],
      ),
    ).run(_request(), tools: [_save]);

    expect(await run.result, 'Sorry.');
    expect(run.log.events.whereType<ApprovalNeeded>(), isEmpty);
    expect(
      run.log.events.whereType<ToolFinished>().single.result.contentText,
      contains('invalid_arguments'),
    );
  });

  test('should report a cancel even when the provider failed first', () async {
    final run = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: const [
          ScriptedReply.error(
            SeiseiException(SeiseiErrorCode.network, 'lost'),
            deltas: ['Hel'],
          ),
        ],
      ),
    ).run(_request());
    run.events.listen((event) {
      if (event is TextDelta) run.cancel();
    });

    await expectLater(run.result, throwsSeiseiError(SeiseiErrorCode.cancelled));
  });

  test('should say in the log what the user can do about a failure', () async {
    final run = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: const [
          ScriptedReply.error(
            RateLimitedException('Slow.', retryAfter: Duration(seconds: 9)),
          ),
        ],
      ),
    ).run(_request());
    await expectLater(run.result, throwsA(isA<RateLimitedException>()));

    final saved = RunLog.fromJson(run.log.toJson());
    final failed = saved.events.last as RunFailed;
    expect(failed.retryAfter, const Duration(seconds: 9));
    expect(failed.isRetryable, isTrue);
  });

  test('should record a tool result as it was, not as it becomes', () async {
    final items = ['x'];
    final result = await Tool.json(
      name: 'list',
      description: 'Lists items.',
      effect: Effect.read,
      handler: (_) => items,
    ).invoke(_call('a', 'list'));
    items.add('later');

    expect(result.content, ['x']);
  });
}

/// Streams one final chunk.
final class _OneChunkProvider implements SeiseiProvider {
  const _OneChunkProvider(this.chunk);

  final GenerationChunk<String> chunk;

  @override
  String get id => 'model';

  @override
  Future<ProviderAvailability> availability() async =>
      const ProviderAvailability.available();

  @override
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request) =>
      throw UnimplementedError();

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) =>
      Stream.value(chunk as GenerationChunk<T>);
}
