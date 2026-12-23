import 'package:kata/agent.dart';
import 'package:kata/kata.dart';
import 'package:seisei/seisei.dart';

/// Seisei tools for a kata [AgentSession].
extension AgentSessionTools on AgentSession {
  /// Tools that let a model read this session and act through its grants.
  ///
  /// - `<prefix>_describe` ([Effect.read]) returns each grant's kind,
  ///   revision, allowed intents, writable IDs and visible state. A grant
  ///   with more than [pageSize] items comes in pages.
  /// - `<prefix>_apply` ([applyEffect], [Effect.write] by default) applies
  ///   one or more intents, in order, through one grant at the revision the
  ///   model last saw. It is left out when no grant allows an intent.
  ///
  /// The apply tool's schema holds exactly the intents the grants allow,
  /// each with its own fields, so a model with guided generation can only
  /// write intents kata understands. The session id never reaches the
  /// model.
  ///
  /// Every kata outcome is a result with a `code`, not an error. A
  /// rejection also has a `message` that says what to do next, and `stale`
  /// carries the fresh grant to retry from.
  ///
  /// The schemas are fixed when this is called. Throws a [StateError] when
  /// the session has expired or been revoked.
  List<Tool<Map<String, Object?>, Map<String, Object?>>> tools({
    String prefix = 'kata',
    Effect applyEffect = Effect.write,
    int pageSize = 25,
  }) {
    final session = _SessionTools(this, pageSize);
    final grants = session.grants();
    final intents = {
      for (final MapEntry(key: name, value: grant) in grants.entries)
        if (grant['intents'] case final List<Object?> types
            when types.isNotEmpty)
          name: types.cast<String>(),
    };
    return [
      Tool(
        name: '${prefix}_describe',
        description:
            'Lists what you may see and change in the app: each grant with '
            'its kind, revision, allowed intents, writable IDs and visible '
            'state. When a grant has a page with a next number, pass its '
            'name and that number as from to read on.',
        input: ObjectSchema(
          optional: {
            'grant': Schema.string(oneOf: [...grants.keys]),
            'from': const Schema.integer(minimum: 0),
          },
        ),
        decode: _wholeNumbers,
        effect: Effect.read,
        handler: session.describe,
      ),
      if (intents.isNotEmpty)
        Tool(
          name: '${prefix}_apply',
          description: _applyDescription(intents),
          input: ObjectSchema(
            required: {
              'grant': Schema.string(oneOf: [...intents.keys]),
              'revision': const Schema.integer(
                minimum: 0,
                description: 'The latest revision you saw for this grant',
              ),
              'intents': Schema.list(
                Schema.tagged('type', {
                  for (final type in intents.values.expand((types) => types))
                    type: _intentSchema(type),
                }),
                minItems: 1,
                description: 'Applied in order, stopping at a rejection',
              ),
            },
          ),
          decode: _wholeNumbers,
          effect: applyEffect,
          handler: session.apply,
        ),
    ];
  }
}

String _applyDescription(Map<String, List<String>> intents) {
  const description =
      'Changes the app through one grant, using only intents and writable '
      'IDs that grant lists. Returns a code and the fresh grant.';
  // An intent with an id needs the drop, which ends it.
  final moves = intents.values.any(
    (types) => types.contains('arrangement.drop'),
  );
  return moves
      ? '$description To move or resize an item, send one intent with its id. '
            'Only to make several changes to it at once, send '
            'arrangement.grab, the changes without an id and '
            'arrangement.drop, together in one call.'
      : description;
}

/// The calls behind the two tools, and the page cursors handed out so far.
final class _SessionTools {
  _SessionTools(this._session, this._pageSize);

  final AgentSession _session;
  final int _pageSize;

  /// kata's cursors hold the session id, so the model gets the index of the
  /// next item instead. Each cursor stays tied to the revision it was read
  /// at, which is how kata notices a change between two pages.
  final _cursors = <(String grant, int from), String>{};

  /// The first page of every grant.
  Map<String, Map<String, Object?>> grants() {
    final body = _session.describe(limit: _pageSize)['body']! as Map;
    return {
      for (final MapEntry(:key, :value) in (body['grants']! as Map).entries)
        key as String: _forModel(key, value as Map<String, Object?>),
    };
  }

  Map<String, Object?> describe(Map<String, Object?> input) {
    final grant = input['grant'] as String?;
    final from = input['from'] as int? ?? 0;
    if (grant == null) {
      if (from > 0) {
        return _rejected(ResultCode.invalid, 'Pass the grant to read on.');
      }
      try {
        return {'code': 'ok', 'grants': grants()};
        // AgentSession has no public closed check: describe() throws a
        // StateError whose message is the result code.
        // ignore: avoid_catching_errors
      } on StateError catch (error) {
        return _rejected(ResultCode.tryParse(error.message)!);
      }
    }
    final after = _cursors[(grant, from)];
    if (from > 0 && after == null) {
      return _rejected(
        ResultCode.invalid,
        'Use the next number of the last page, or leave from out.',
      );
    }
    final page = _session.page(grant, limit: _pageSize, after: after);
    return switch (page.value) {
      final value? => {
        'code': 'ok',
        'grants': {grant: _forModel(grant, value)},
      },
      null => {
        ..._rejected(page.code, page.message),
        if (page.code == ResultCode.stale) 'grant': _firstPage(grant),
      },
    };
  }

  Map<String, Object?> apply(Map<String, Object?> input) {
    final grant = input['grant']! as String;
    final intents = input['intents']! as List<Object?>;
    final result = _session.apply({
      'format': AgentSession.requestFormat,
      'version': AgentSession.version,
      'revision': input['revision'],
      'body': {
        'session': _session.id,
        'grant': grant,
        'intents': [
          for (final intent in intents)
            _toKata(intent! as Map<String, Object?>),
        ],
      },
    });
    if (!result.isAccepted) {
      return {
        ..._rejected(result.code, result.message),
        if (result.code == ResultCode.stale) 'grant': _firstPage(grant),
      };
    }
    // A batch stops at its first rejection, which is then the last result.
    final results = result.value!['results']! as List<Object?>;
    final last = ResultCode.tryParse(results.last! as String)!;
    return {
      'code': result.code.code,
      if (!last.isAccepted)
        'stopped': _rejected(last, 'intents/${results.length - 1}'),
      'grant': _firstPage(grant),
    };
  }

  /// kata sends the whole grant back after a change; a page keeps the reply
  /// small.
  Map<String, Object?> _firstPage(String grant) {
    final page = _session.page(grant, limit: _pageSize).value;
    return page == null ? const {'closed': true} : _forModel(grant, page);
  }

  Map<String, Object?> _forModel(String name, Map<String, Object?> grant) {
    final page = grant['page'] as Map<String, Object?>?;
    if (page == null) return grant;
    final from = page['offset']! as int;
    final total = page['total']! as int;
    final after = page['after'] as String?;
    if (after != null) _cursors[(name, from + _pageSize)] = after;
    return {
      for (final MapEntry(:key, :value) in grant.entries)
        if (key != 'page') key: value,
      if (from > 0 || after != null)
        'page': {
          'from': from,
          'total': total,
          if (after != null) 'next': from + _pageSize,
        },
    };
  }
}

Map<String, Object?> _rejected(ResultCode code, [String? detail]) => {
  'code': code.code,
  'message': [?detail, ?_advice(code)].join(': '),
};

/// What a model should do about a rejection.
String? _advice(ResultCode code) => switch (code) {
  ResultCode.denied =>
    'That ID or intent is not allowed. Use only the intents and writable '
        'IDs the grant lists.',
  ResultCode.disabled => 'That item is disabled right now.',
  ResultCode.unavailable =>
    'That does not apply to the current state, such as a drop with nothing '
        'grabbed.',
  ResultCode.stale =>
    'The app changed since that revision. Look at the grant and decide '
        'again.',
  ResultCode.expired => 'Your access has run out. Stop and tell the user.',
  ResultCode.revoked => 'Your access was closed. Stop and tell the user.',
  ResultCode.wrongSession ||
  ResultCode.unknown ||
  ResultCode.invalid ||
  ResultCode.unsupportedVersion ||
  ResultCode.changed ||
  ResultCode.unchanged => null,
};

/// The fields of [type], in a form every model API can generate.
ObjectSchema _intentSchema(String type) {
  if (type == 'selection.update') return _membership;
  final schema = KataIntent.schemas[type]!;
  return ObjectSchema(
    name: schema.name,
    description: schema.description,
    required: schema.required.map(_withoutPattern),
    optional: schema.optional.map(_withoutPattern),
    allowUnknown: schema.allowUnknown,
  );
}

/// kata's IDs carry the pattern `\S`, "not blank". Guided generation may
/// read a pattern as the whole text, which would leave one-letter IDs.
/// kata rejects blank IDs itself.
MapEntry<String, Schema> _withoutPattern(String name, Schema schema) =>
    MapEntry(name, switch (schema) {
      StringSchema(pattern: _?, :final oneOf, :final description) =>
        StringSchema(oneOf: oneOf, description: description),
      ListSchema(:final items, :final description) => ListSchema(
        _withoutPattern(name, items).value,
        minItems: schema.minItems,
        maxItems: schema.maxItems,
        description: description,
      ),
      _ => schema,
    });

/// `selection.update` takes a map from ID to flag, which guided generation
/// cannot write. The model sends a list, and [_toKata] makes the map.
const _membership = ObjectSchema(
  name: 'UpdateMembership',
  required: {
    'values': ListSchema(
      ObjectSchema(
        name: 'Membership',
        required: {'id': StringSchema(), 'selected': BooleanSchema()},
      ),
      minItems: 1,
    ),
  },
);

/// [json] with whole doubles as ints. Some models write every number as a
/// double, which an integer schema accepts and a cast to int does not.
Map<String, Object?> _wholeNumbers(Map<String, Object?> json) {
  Object? convert(Object? value) => switch (value) {
    final double number
        when number.isFinite && number == number.truncateToDouble() =>
      number.toInt(),
    final List<Object?> items => [...items.map(convert)],
    final Map<String, Object?> map => _wholeNumbers(map),
    _ => value,
  };
  return {
    for (final MapEntry(:key, :value) in json.entries) key: convert(value),
  };
}

Map<String, Object?> _toKata(Map<String, Object?> intent) => {
  ...intent,
  if (intent['type'] == 'selection.update')
    'values': {
      for (final value in intent['values']! as List<Object?>)
        if (value case {'id': final String id, 'selected': final bool selected})
          id: selected,
    },
};
