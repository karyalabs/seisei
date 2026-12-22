import 'dart:convert';

import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

final _request = GenerationRequest<String>(
  prompt: 'Remember milk.',
  decode: (raw) => raw! as String,
);

const _note = ObjectSchema(name: 'Note', required: {'text': StringSchema()});

void main() {
  Tool<String, String> save(List<String> notes) => Tool<String, String>(
    name: 'save',
    description: 'Saves a note.',
    input: _note,
    decode: (json) => json['text']! as String,
    effect: Effect.write,
    handler: (text) {
      notes.add(text);
      return 'saved';
    },
  );

  test('should replay a recorded run with no model', () async {
    final notes = <String>[];
    final recorded = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: const [
          ScriptedReply.toolCalls([
            ToolCall(id: 'a', name: 'save', arguments: {'text': 'milk'}),
          ]),
          ScriptedReply.value('Saved.', deltas: ['Saved.']),
        ],
      ),
    ).run(_request, tools: [save(notes)]);
    await for (final event in recorded.events) {
      if (event is ApprovalNeeded) {
        recorded.decide(event.call.id, const ApprovalDecision.approve());
      }
    }
    final saved = RunLog.fromJson(
      jsonDecode(jsonEncode(recorded.log.toJson())) as Map<String, Object?>,
    );

    final replayed = await replayRun(
      saved,
      (client) => client.run(_request, tools: [save(notes)]),
    );

    expect(await replayed.result, 'Saved.');
    expect(replayed.log.events, saved.events);
    expect(notes, ['milk', 'milk']);
  });

  ScriptedReply saveCall(String text) => ScriptedReply.toolCalls([
    // Some servers repeat ids, or send none.
    ToolCall(id: '', name: 'save', arguments: {'text': text}),
  ]);

  test('should answer a repeated call id in the recorded order', () async {
    final recorded = SeiseiClient(
      provider: ScriptedProvider(
        id: 'model',
        replies: [
          saveCall('milk'),
          saveCall('beer'),
          const ScriptedReply.value('Saved.'),
        ],
      ),
    ).run(_request, tools: [save([])]);
    await for (final event in recorded.events) {
      if (event case ApprovalNeeded(:final call)) {
        recorded.decide(
          call.id,
          call.arguments['text'] == 'milk'
              ? const ApprovalDecision.approve()
              : const ApprovalDecision.deny(reason: 'not beer'),
        );
      }
    }

    final notes = <String>[];
    final replayed = await replayRun(
      recorded.log,
      (client) => client.run(_request, tools: [save(notes)]),
    );

    expect(replayed.log.events, recorded.log.events);
    expect(notes, ['milk']);
  });

  test('should replay how a run failed', () async {
    const down = SeiseiException(SeiseiErrorCode.network, 'No connection.');
    final replies = {
      'in the first step': const [
        ScriptedReply.error(down, deltas: ['Sa']),
      ],
      'after a tool call': [saveCall('milk'), const ScriptedReply.error(down)],
      'cancelled before the approval': [saveCall('beer')],
    };
    for (final MapEntry(key: reason, value: replies) in replies.entries) {
      final recorded = SeiseiClient(
        provider: ScriptedProvider(id: 'model', replies: replies),
      ).run(_request, tools: [save([])]);
      await for (final event in recorded.events) {
        if (event case ApprovalNeeded(:final call)) {
          call.arguments['text'] == 'milk'
              ? recorded.decide(call.id, const ApprovalDecision.approve())
              : recorded.cancel();
        }
      }

      final replayed = await replayRun(
        recorded.log,
        (client) => client.run(_request, tools: [save([])]),
      );

      expect(replayed.log.events, recorded.log.events, reason: reason);
      expect(replayed.log.events.last, isA<RunFailed>(), reason: reason);
    }
  });

  test('should keep usage and the finish reason when generating', () async {
    const usage = GenerationUsage(inputTokens: 3, outputTokens: 2);
    final provider = ReplayProvider(
      RunLog(const [
        StepFinished(
          step: 1,
          toolCalls: [],
          output: 'Saved.',
          finishReason: FinishReason.stop,
          usage: usage,
        ),
      ]),
    );

    final response = await provider.generate(_request);

    expect(response.finishReason, FinishReason.stop);
    expect(response.usage?.totalTokens, 5);
  });

  test('should stop where the app cancelled the recorded run', () async {
    final ran = <String>[];
    Run<String> start(SeiseiClient client) => client.run(
      _request,
      tools: [save(ran)],
      approval: ApprovalPolicy.allowAll,
    );
    final recorded = start(
      SeiseiClient(
        provider: ScriptedProvider(
          id: 'model',
          replies: const [
            ScriptedReply.toolCalls([
              ToolCall(id: 'a', name: 'save', arguments: {'text': 'milk'}),
              ToolCall(id: 'b', name: 'save', arguments: {'text': 'beer'}),
            ]),
          ],
        ),
      ),
    );
    await for (final event in recorded.events) {
      if (event is ToolFinished) recorded.cancel();
    }
    ran.clear();

    final replayed = await replayRun(recorded.log, start);

    expect(replayed.log.events, recorded.log.events);
    expect(ran, ['milk']);
  });
}
