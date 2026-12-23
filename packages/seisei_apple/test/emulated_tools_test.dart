import 'package:seisei/seisei.dart';
import 'package:seisei_apple/seisei_apple.dart';
import 'package:test/test.dart';

void main() {
  test(
    'should run tools on Foundation Models through emulated tools',
    () async {
      final backend = _StepBackend([
        {
          'step': {
            'action': 'add_tile',
            'arguments': {
              'title': 'Rain',
              'size': {'width': 2, 'height': 1},
            },
          },
        },
        {
          'step': {
            'action': 'answer',
            'answer': {'summary': 'Added Rain.'},
          },
        },
      ]);
      final added = <String>[];
      final addTile = Tool<String, String>(
        name: 'add_tile',
        description: 'Adds a tile.',
        input: const ObjectSchema(
          required: {
            'title': StringSchema(),
            'size': ObjectSchema(
              name: 'Size',
              required: {'width': IntegerSchema(), 'height': IntegerSchema()},
            ),
          },
        ),
        decode: (json) => json['title']! as String,
        effect: Effect.read,
        handler: (title) {
          added.add(title);
          return 'ok';
        },
      );
      final provider = AppleFoundationModelsProvider(
        backend: backend,
      ).withEmulatedTools();

      final run = SeiseiClient(provider: provider).run(
        GenerationRequest<String>.structured(
          prompt: 'Add a rain tile.',
          schema: const ObjectSchema(required: {'summary': StringSchema()}),
          fromJson: (json) => json['summary']! as String,
        ),
        tools: [addTile],
      );

      expect(await run.result, 'Added Rain.');
      expect(added, ['Rain']);
      final schema = backend.requests.first.schema!;
      expect(schema['title'], 'ToolStep');
      expect(
        (schema[r'$defs']! as Map).keys,
        containsAll(['Call_add_tile', 'add_tile_args', 'Size', 'Final_answer']),
      );
      expect(backend.requests.last.prompt, contains('add_tile returned: ok'));
    },
  );
}

/// Streams each queued value as the final chunk of one request.
final class _StepBackend implements AppleFoundationModelsBackend {
  _StepBackend(this._steps);

  final List<Object?> _steps;
  final List<AppleFoundationModelsRequest> requests = [];

  @override
  Future<AppleFoundationModelsAvailability> availability() async =>
      const AppleFoundationModelsAvailability(systemAvailable: true);

  @override
  Future<Object?> respond(AppleFoundationModelsRequest request) async {
    requests.add(request);
    return _steps.removeAt(0);
  }

  @override
  Stream<Object?> stream(AppleFoundationModelsRequest request) async* {
    requests.add(request);
    yield AppleFoundationModelsDone(_steps.removeAt(0));
  }

  @override
  Future<void> closeSession(String sessionId) async {}
}
