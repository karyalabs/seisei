import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

final _weather = Tool<String, String>(
  name: 'weather',
  description: 'Current weather in a city.',
  input: const ObjectSchema(
    name: 'City',
    required: {'city': StringSchema()},
  ),
  decode: (json) => json['city']! as String,
  effect: Effect.read,
  handler: (city) => 'sunny in $city',
);

/// A structured-output-only model, like Apple Foundation Models.
ScriptedProvider _onDevice(List<ScriptedReply> replies) => ScriptedProvider(
  id: 'on_device',
  replies: replies,
  capabilities: {
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.onDeviceInference,
  },
);

void main() {
  test('should run a tool and then answer on a provider without tool '
      'calling', () async {
    final inner = _onDevice(const [
      ScriptedReply.value({
        'step': {
          'action': 'weather',
          'arguments': {'city': 'Oslo'},
        },
      }),
      ScriptedReply.value({
        'step': {'action': 'answer', 'answer': 'It is sunny in Oslo.'},
      }),
    ]);
    final client = SeiseiClient(provider: inner.withEmulatedTools());

    final run = client.run(
      GenerationRequest<String>(
        prompt: 'Weather in Oslo?',
        instructions: 'Be brief.',
        decode: (raw) => raw! as String,
      ),
      tools: [_weather],
    );

    expect(await run.result, 'It is sunny in Oslo.');
    final events = await run.events.toList();
    expect(
      events.whereType<ToolFinished>().single.result.content,
      'sunny in Oslo',
    );
    expect(events.whereType<TextDelta>().single.text, 'It is sunny in Oslo.');

    final first = inner.requests.first;
    expect(first.tools, isEmpty);
    expect(first.schema?.name, 'ToolStep');
    expect(first.instructions, startsWith('Be brief.\n\nYou can call tools.'));
    expect(first.instructions, contains('- weather: Current weather'));
    expect(
      (await client.provider.availability()).capabilities,
      containsAll([ModelCapability.toolCalling, ModelCapability.multiTurn]),
    );
  });

  test('should flatten the conversation for a single-turn provider', () async {
    final inner = _onDevice(const [
      ScriptedReply.value({
        'step': {
          'action': 'weather',
          'arguments': {'city': 'Oslo'},
        },
      }),
      ScriptedReply.value({
        'step': {
          'action': 'answer',
          'answer': {'summary': 'Sunny'},
        },
      }),
    ]);
    final run = SeiseiClient(provider: inner.withEmulatedTools()).run(
      GenerationRequest<String>.structured(
        prompt: 'Weather in Oslo?',
        schema: const ObjectSchema(required: {'summary': StringSchema()}),
        fromJson: (json) => json['summary']! as String,
      ),
      tools: [_weather],
    );

    expect(await run.result, 'Sunny');
    final second = inner.requests.last;
    expect(second.messages, [
      const GenerationMessage.user(
        'Conversation so far:\n'
        'User: Weather in Oslo?\n'
        'Assistant called weather {"city":"Oslo"}\n'
        'weather returned: sunny in Oslo\n'
        '\n'
        'Choose the next step.',
      ),
    ]);
  });

  test('should convert a raw JSON Schema tool and decode its call', () async {
    final opened = <Map<String, Object?>>[];
    final open = Tool.json(
      name: 'open_note',
      description: 'Opens a note.',
      effect: Effect.read,
      parameters: const {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
          'mode': {
            'enum': ['read', 'edit'],
          },
        },
        'required': ['id'],
      },
      handler: (arguments) {
        opened.add(arguments);
        return 'opened';
      },
    );
    final inner = _onDevice(const [
      ScriptedReply.value({
        'step': {
          'action': 'open_note',
          'arguments': {'id': 'n1', 'mode': 'edit'},
        },
      }),
      ScriptedReply.value({
        'step': {'action': 'answer', 'answer': 'Done.'},
      }),
    ]);
    final run = SeiseiClient(provider: inner.withEmulatedTools()).run(
      GenerationRequest<String>(
        prompt: 'Open n1',
        decode: (raw) => raw! as String,
      ),
      tools: [open],
    );

    expect(await run.result, 'Done.');
    expect(opened, [
      {'id': 'n1', 'mode': 'edit'},
    ]);
    final step = inner.requests.first.schema!.required['step']!;
    final variant = (step as TaggedSchema).variants['open_note']!;
    final arguments = variant.required['arguments']! as ObjectSchema;
    expect(arguments.required.keys, ['id']);
    expect(arguments.optional['mode'], isA<StringSchema>());
  });

  test(
    'should pass requests through to a provider with tool calling',
    () async {
      final inner = ScriptedProvider(
        id: 'cloud',
        replies: const [ScriptedReply.value('hi')],
      );
      final run = SeiseiClient(provider: inner.withEmulatedTools()).run(
        GenerationRequest<String>(
          prompt: 'Hi',
          decode: (raw) => raw! as String,
        ),
        tools: [_weather],
      );

      expect(await run.result, 'hi');
      expect(inner.requests.single.tools.single.name, 'weather');
      expect(inner.requests.single.schema, isNull);
    },
  );

  test('should carry the images of every turn', () {
    final cat = GenerationImage.url(Uri.parse('https://pics.test/cat.png'));
    final dog = GenerationImage.url(Uri.parse('https://pics.test/dog.png'));

    final flat = EmulatedTools.flattenConversation([
      GenerationMessage.user('This is Tom.', images: [cat]),
      const GenerationMessage.assistant(text: 'Hi Tom.'),
      GenerationMessage.user('And this?', images: [dog]),
    ]).single;

    expect(flat.images, [cat, dog]);
    expect(flat.text, contains('This is Tom. [image 1]'));
    expect(flat.text, contains('And this? [image 2]'));
  });

  test('should ask for JSON text when a tool takes any fields', () async {
    final received = <Map<String, Object?>>[];
    final inner = _onDevice(const [
      ScriptedReply.value({
        'step': {'action': 'log', 'arguments': '{"level": "info"}'},
      }),
      ScriptedReply.value({
        'step': {'action': 'answer', 'answer': 'Logged.'},
      }),
    ]);
    // The router comes back with its providers wrapped, not itself.
    final router = SeiseiRouter([inner]).withEmulatedTools();
    final run = SeiseiClient(provider: router).run(
      GenerationRequest.text(
        'Log it.',
        privacyPolicy: PrivacyPolicy.cloudAllowed,
      ),
      tools: [
        Tool.json(
          name: 'log',
          description: 'Logs fields.',
          parameters: const {'type': 'object', 'additionalProperties': true},
          effect: Effect.read,
          handler: received.add,
        ),
      ],
    );

    expect(await run.result, 'Logged.');
    expect(received, [
      {'level': 'info'},
    ]);
  });

  test(
    'should let the model correct a bad call without asking anyone',
    () async {
      final asked = <Object?>[];
      Tool<Object?, Object?> tool(
        String name,
        Map<String, Object?> parameters,
      ) => Tool.json(
        name: name,
        description: name,
        effect: Effect.write,
        parameters: parameters,
        handler: (arguments) => arguments,
      );
      final tools = [
        _weather,
        tool('delete', {
          'type': 'object',
          'properties': {
            'id': {'type': 'integer'},
          },
          'required': ['id'],
        }),
        // Outside the common subset, so the model writes text.
        tool('open', {'type': 'object', 'additionalProperties': true}),
      ];
      for (final (step, message) in [
        (
          {
            'action': 'delete',
            'arguments': {'id': 'seven'},
          },
          'integer.expected',
        ),
        (
          {'action': 'weather', 'arguments': '{"city":"Oslo"}'},
          'object.expected',
        ),
        ({'action': 'weather'}, 'field.required'),
        ({'action': 'open', 'arguments': 'nope'}, 'not valid JSON'),
        ({'action': 'fly', 'arguments': <String, Object?>{}}, 'No tool named'),
      ]) {
        final inner = _onDevice([
          ScriptedReply.value({'step': step}),
          const ScriptedReply.value({
            'step': {'action': 'answer', 'answer': 'Sorry.'},
          }),
        ]);
        // Wrapped in everything that must not get in the way.
        final provider = SeiseiRouter([
          inner,
        ]).withRetry().observe((_) {}).withEmulatedTools();
        final run = SeiseiClient(
          provider: provider,
        ).run(GenerationRequest.text('Go'), tools: tools);

        expect(await run.result, 'Sorry.', reason: '$step');
        expect(inner.requests.last.prompt, contains(message));
        asked.addAll(run.log.events.whereType<ApprovalNeeded>());
      }
      expect(asked, isEmpty);
    },
  );
}
