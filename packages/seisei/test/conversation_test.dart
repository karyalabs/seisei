import 'dart:typed_data';

import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

final _weather = Tool<String, String>(
  name: 'weather',
  description: 'Current weather in a city.',
  input: const ObjectSchema(required: {'city': StringSchema()}),
  decode: (json) => json['city']! as String,
  effect: Effect.read,
  handler: (city) => 'sunny in $city',
);

final _png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]);

const _call = ToolCall(
  id: 'a',
  name: 'weather',
  arguments: {'city': 'Pune'},
);

GenerationMessage _user(String text) => GenerationMessage.user(text);

GenerationMessage _assistant(String text) =>
    GenerationMessage.assistant(text: text);

(Conversation, ScriptedProvider) _chat(
  List<ScriptedReply> replies, {
  List<GenerationMessage> history = const [],
  int? maxMessages,
}) {
  final provider = ScriptedProvider(id: 'model', replies: replies);
  return (
    Conversation(
      SeiseiClient(provider: provider),
      instructions: 'Be brief.',
      history: history,
      tools: [_weather],
      maxMessages: maxMessages,
    ),
    provider,
  );
}

void main() {
  test('should send the whole history and keep each finished turn', () async {
    final (chat, provider) = _chat([
      const ScriptedReply.value('Hello.', deltas: ['Hel', 'lo.']),
      const ScriptedReply.value('Fine.'),
    ]);
    final changes = <void>[];
    chat.changes.listen(changes.add);

    expect(await chat.send('Hi').result, 'Hello.');
    expect(await chat.send('How are you?').result, 'Fine.');

    expect(chat.history, [
      _user('Hi'),
      _assistant('Hello.'),
      _user('How are you?'),
      _assistant('Fine.'),
    ]);
    expect(provider.requests.last.messages, chat.history.take(3));
    expect(provider.requests.last.instructions, 'Be brief.');
    expect(chat.isBusy, isFalse);
    await pumpEventQueue();
    expect(changes, hasLength(4));
  });

  test('should record tool turns exactly as the model saw them', () async {
    final (chat, provider) = _chat([
      const ScriptedReply.toolCalls([_call]),
      const ScriptedReply.value('Sunny.'),
      const ScriptedReply.value('You are welcome.'),
    ]);

    await chat.send('Weather in Pune?').result;
    await chat.send('Thanks').result;

    expect(chat.history.take(4), [
      _user('Weather in Pune?'),
      const GenerationMessage.assistant(toolCalls: [_call]),
      const GenerationMessage.toolResult(
        ToolResult(callId: 'a', name: 'weather', content: 'sunny in Pune'),
      ),
      _assistant('Sunny.'),
    ]);
    // The tool step's follow-up request is the recorded turn so far.
    expect(provider.requests[1].messages, chat.history.take(3));
  });

  test('should keep history and offer retry when a turn fails', () async {
    final (chat, provider) = _chat([
      const ScriptedReply.value('One.'),
      const ScriptedReply.error(
        SeiseiException(SeiseiErrorCode.providerUnavailable, 'down'),
      ),
      const ScriptedReply.value('Two.'),
      const ScriptedReply.value('Two, again.'),
    ]);
    await chat.send('First').result;

    await expectLater(chat.send('Second').result, throwsA(isA<Exception>()));
    expect(chat.history, [_user('First'), _assistant('One.')]);
    expect(chat.failed, [_user('Second')]);

    expect(await chat.retry().result, 'Two.');
    expect(chat.failed, isNull);
    expect(await chat.retry().result, 'Two, again.');
    expect(chat.history.skip(2), [_user('Second'), _assistant('Two, again.')]);
    expect(provider.requests.last.messages, chat.history.take(3));

    expect(chat.undo(), [_user('Second'), _assistant('Two, again.')]);
    expect(chat.history, hasLength(2));
  });

  test('should drop whole old turns past maxMessages', () async {
    final (chat, provider) = _chat(
      [const ScriptedReply.value('Ok.')],
      maxMessages: 3,
      history: [
        _user('Weather?'),
        const GenerationMessage.assistant(toolCalls: [_call]),
        const GenerationMessage.toolResult(
          ToolResult(callId: 'a', name: 'weather', content: 'sunny'),
        ),
        _assistant('Sunny.'),
        _user('Thanks'),
        _assistant('Sure.'),
      ],
    );

    await chat.send('Bye').result;

    // The tool turn would not fit whole, so it is left out entirely.
    expect(provider.requests.single.messages, [
      _user('Thanks'),
      _assistant('Sure.'),
      _user('Bye'),
    ]);
    expect(chat.history, hasLength(8));
  });

  test('should round-trip through JSON and reject bad messages', () {
    final (chat, _) = _chat(
      const [],
      history: [
        const GenerationMessage.system('Rules.'),
        GenerationMessage.user(
          'Weather?',
          images: [
            GenerationImage.url(Uri.parse('https://pics.test/sky.jpg')),
            GenerationImage.bytes(_png),
          ],
        ),
        const GenerationMessage.assistant(
          text: 'Checking.',
          toolCalls: [_call],
        ),
        const GenerationMessage.toolResult(
          ToolResult(callId: 'a', name: 'weather', content: {'sky': 'clear'}),
        ),
      ],
    );
    final json = chat.toJson();
    expect(json['format'], 'seisei.conversation');

    final restored = Conversation.fromJson(json, chat.client);
    expect(restored.history, chat.history);

    final bad = {
      ...json,
      'body': {
        'messages': [
          {'role': 'user', 'text': 'Hi'},
          {
            'role': 'assistant',
            'toolCalls': [
              {'id': 'a', 'name': 'weather'},
            ],
          },
        ],
      },
    };
    expect(
      () => Conversation.fromJson(bad, chat.client),
      throwsA(
        isA<DecodeException>().having(
          (e) => e.path,
          'path',
          startsWith('/body/messages/1/toolCalls/0'),
        ),
      ),
    );
    expect(
      () => GenerationMessage.fromJson(const {'role': 'robot', 'text': 'x'}),
      throwsA(isA<DecodeException>().having((e) => e.path, 'path', '/role')),
    );
  });
}
