import 'dart:io';

import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';

Future<void> main() async {
  const schema = ObjectSchema(
    name: 'Summary',
    required: {'text': StringSchema()},
  );
  const provider = FakeProvider(
    id: 'offline',
    capabilities: {
      ModelCapability.structuredGeneration,
      ModelCapability.onDeviceInference,
    },
    rawValue: {
      'text': 'Seisei defines typed, testable generation contracts for Dart.',
    },
  );
  const client = SeiseiClient(provider: provider);

  final response = await client.generate(
    GenerationRequest<_Summary>(
      prompt: 'Summarize Seisei in one line.',
      privacyPolicy: PrivacyPolicy.onDeviceOnly,
      decode: (rawValue) => schema.decodeOutput(rawValue, _Summary.fromJson),
    ),
  );

  stdout.writeln(response.value.text);

  await _conversation();
}

/// A two-turn chat with a tool, saved and restored, on a scripted model.
Future<void> _conversation() async {
  final clock = Tool<Object?, String>(
    name: 'clock',
    description: 'The current time.',
    input: const ObjectSchema(),
    decode: (_) => null,
    effect: Effect.read,
    handler: (_) => '09:30',
  );
  final client = SeiseiClient(
    provider: ScriptedProvider(
      id: 'offline-chat',
      replies: [
        const ScriptedReply.toolCalls([ToolCall(id: 'c1', name: 'clock')]),
        const ScriptedReply.value('It is 09:30.'),
        const ScriptedReply.value('You are welcome.'),
      ],
    ),
  );
  final chat = Conversation(client, tools: [clock]);
  stdout.writeln(await chat.send('What time is it?').result);

  final restored = Conversation.fromJson(chat.toJson(), client);
  await restored.send('Thanks!').result;
  for (final message in restored.history) {
    final content =
        message.text ??
        message.toolResult?.contentText ??
        'calls ${message.toolCalls.map((call) => call.name).join(', ')}';
    stdout.writeln('  ${message.role.name}: $content');
  }
}

final class _Summary {
  const _Summary(this.text);

  factory _Summary.fromJson(Map<String, Object?> object) {
    return _Summary(object['text']! as String);
  }

  final String text;
}
