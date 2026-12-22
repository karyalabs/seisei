import 'package:kata/agent.dart';
import 'package:kata/kata.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_kata/seisei_kata.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

const tiles = [
  ArrangementTile(
    id: 'news',
    label: 'News',
    placement: GridPlacement(column: 0, row: 0, width: 4, height: 2),
  ),
  ArrangementTile(
    id: 'weather',
    label: 'Weather',
    placement: GridPlacement(column: 4, row: 0, width: 3),
  ),
];

const List<Json> move = [
  {'type': 'arrangement.grab', 'id': 'weather'},
  {'type': 'arrangement.nudge', 'dx': 2, 'dy': null},
  {'type': 'arrangement.drop'},
];

const Json moveAlone = {
  'type': 'arrangement.nudge',
  'id': 'weather',
  'dx': 2,
  'dy': null,
};

typedef Json = Map<String, Object?>;

Json change(String grant, int revision, List<Object?> intents) => {
  'grant': grant,
  'revision': revision,
  'intents': intents,
};

void main() {
  late Arrangement board;
  late AgentSession session;
  setUp(() {
    board = Arrangement.grid(tiles: tiles);
    session = AgentSession(
      grants: {
        'board': board.grant(
          visible: ['news', 'weather'],
          writable: ['weather'],
        ),
      },
    );
    addTearDown(board.dispose);
  });

  // Runs one tool as a run would, with the arguments checked first.
  Future<Json> Function(String name, [Json arguments]) caller(
    AgentSession session, {
    int pageSize = 25,
  }) {
    final tools = {
      for (final tool in session.tools(pageSize: pageSize)) tool.name: tool,
    };
    return (name, [arguments = const {}]) async {
      final result = await tools[name]!.invoke(
        ToolCall(id: '1', name: name, arguments: arguments),
      );
      expect(result.isError, isFalse, reason: result.contentText);
      expect(result.contentText, isNot(contains(session.id)));
      return result.content! as Json;
    };
  }

  for (final native in [true, false]) {
    test('should move a tile in one approved call '
        '${native ? 'with' : 'without'} native tool calling', () async {
      final arguments = {
        // Alone it needs the id, together with others a grab and a drop.
        ...change('board', 0, native ? [moveAlone] : move),
        // Small models may write every number as a double.
        if (!native) 'revision': 0.0,
      };
      final provider = ScriptedProvider(
        id: 'scripted',
        capabilities: {
          ModelCapability.structuredGeneration,
          ModelCapability.streaming,
          ModelCapability.onDeviceInference,
          if (native) ...{
            ModelCapability.toolCalling,
            ModelCapability.multiTurn,
          },
        },
        replies: native
            ? [
                ScriptedReply.toolCalls([
                  ToolCall(id: '1', name: 'kata_apply', arguments: arguments),
                ]),
                const ScriptedReply.value('done'),
              ]
            : [
                ScriptedReply.value({
                  'step': {'action': 'kata_apply', 'arguments': arguments},
                }),
                const ScriptedReply.value({
                  'step': {'action': 'answer', 'answer': 'done'},
                }),
              ],
      );
      final run = SeiseiClient(provider: provider.withEmulatedTools()).run(
        GenerationRequest.text('Move the weather tile right'),
        tools: session.tools(),
      );
      run.events.listen((event) {
        if (event is ApprovalNeeded) {
          run.decide(event.call.id, const ApprovalDecision.approve());
        }
      });

      expect(await run.result, 'done');
      expect(board.state.grabbed, isNull);
      expect(board.state.tiles.last.placement.column, 6);
      expect(run.log.events.whereType<ApprovalNeeded>(), hasLength(1));
    });
  }

  test('should offer only granted intents, in closed and named schemas', () {
    final choices = SelectionController(const [Choice('a', 'A')]);
    addTearDown(choices.dispose);
    final session = AgentSession(
      grants: {
        'choices': choices.grant(
          visible: ['a'],
          writable: ['a'],
          intents: {Select, SetSelection, UpdateMembership},
        ),
        'board': board.grant(visible: ['news'], intents: {}),
      },
    );
    final apply = session.tools().last;
    final intents = (apply.input!.required['intents']! as ListSchema).items;

    expect((intents as TaggedSchema).variants.keys, [
      'selection.select',
      'selection.set',
      'selection.update',
    ]);
    expect(apply.definition.parameters['properties'], {
      'grant': {
        'type': 'string',
        'enum': ['choices'],
      },
      'revision': anything,
      'intents': anything,
    });
    final schema = apply.definition.parameters.toString();
    expect(schema, isNot(contains('additionalProperties: true')));
    expect(schema, isNot(contains('pattern')));
  });

  test('should write selection membership from a list', () async {
    final choices = SelectionController(
      const [Choice('a', 'A'), Choice('b', 'B')],
    )..apply(const Select('a'));
    addTearDown(choices.dispose);
    final call = caller(
      AgentSession(
        grants: {
          'choices': choices.grant(
            visible: ['a', 'b'],
            writable: ['a', 'b'],
            intents: {UpdateMembership},
          ),
        },
      ),
    );

    final result = await call(
      'kata_apply',
      change('choices', choices.revision, [
        {
          'type': 'selection.update',
          'values': [
            {'id': 'a', 'selected': false},
            {'id': 'b', 'selected': true},
          ],
        },
      ]),
    );
    expect(result['code'], 'changed');
    expect(choices.state.selected, {'b'});
  });

  test('should say what to do after each rejection', () async {
    final call = caller(session);
    const grabWeather = {'type': 'arrangement.grab', 'id': 'weather'};
    const grabNews = {'type': 'arrangement.grab', 'id': 'news'};

    final stale = await call('kata_apply', change('board', 9, [grabWeather]));
    expect(stale['code'], 'stale');
    expect(stale['grant'], containsPair('revision', 0));

    final denied = await call('kata_apply', change('board', 0, [grabNews]));
    expect(denied['code'], 'denied');
    expect(denied['message'], contains('not allowed'));

    final stopped = await call(
      'kata_apply',
      change('board', 0, [grabWeather, grabNews, move.last]),
    );
    expect(stopped['code'], 'changed');
    expect(stopped['stopped'], {
      'code': isNot('changed'),
      'message': startsWith('intents/1: '),
    });
    expect(board.state.grabbed, 'weather');

    session.revoke();
    for (final result in [
      await call('kata_describe'),
      await call('kata_apply', change('board', 1, move)),
    ]) {
      expect(result, {'code': 'revoked', 'message': contains('closed')});
    }
  });

  test('should page a large grant without mixing revisions', () async {
    final ids = [for (var i = 0; i < 5; i++) 'item$i'];
    final list = SelectionController([for (final id in ids) Choice(id, id)]);
    addTearDown(list.dispose);
    final call = caller(
      AgentSession(
        grants: {'list': list.grant(visible: ids, writable: ids)},
      ),
      pageSize: 2,
    );
    Json grant(Json result) => (result['grants']! as Json)['list']! as Json;

    final first = grant(await call('kata_describe'));
    expect(first['writable'], ['item0', 'item1']);
    expect(first['page'], {'from': 0, 'total': 5, 'next': 2});
    final second = await call('kata_describe', {'grant': 'list', 'from': 2});
    expect(grant(second)['page'], {'from': 2, 'total': 5, 'next': 4});

    list.apply(const Select('item0'));
    final stale = await call('kata_describe', {'grant': 'list', 'from': 4});
    expect(stale['code'], 'stale');
    expect((stale['grant']! as Json)['revision'], list.revision);
  });
}
