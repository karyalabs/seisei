import 'dart:async';
import 'dart:convert';

import 'package:kiso/kiso.dart';
import 'package:meta/meta.dart';
import 'package:seisei/src/output.dart';

/// What running a [Tool] can do to the world outside the model.
///
/// Approval policies decide on effects rather than on tool names, so "ask
/// before anything that writes or leaves the device" is one rule.
enum Effect {
  /// Only reads app state. Running it twice changes nothing.
  read,

  /// Changes app state on this device.
  write,

  /// Reaches outside the app: the network, another app, a message sent.
  external,
}

/// A typed tool the model may call during a run.
///
/// The model sends JSON arguments. They are validated against [input] and
/// decoded with `decode` before `handler` runs, and the handler's output is
/// turned back into JSON with `encode`. Invalid arguments and handler
/// exceptions go back to the model as error results, so it can recover.
///
/// ```dart
/// final addTile = Tool<AddTile, TileRef>(
///   name: 'board_add_tile',
///   description: 'Adds a tile to the current board.',
///   input: AddTile.schema,
///   decode: AddTile.fromJson,
///   encode: (ref) => ref.toJson(),
///   effect: Effect.write,
///   handler: board.add,
/// );
/// ```
final class Tool<I, O> {
  /// Creates a tool.
  ///
  /// [_encode] may be left out when [O] is already JSON-compatible.
  Tool({
    required this.name,
    required this.description,
    required ObjectSchema this.input,
    required this._decode,
    required this.effect,
    required this._handler,
    this._encode,
  }) : _parameters = input.toJsonSchema() {
    _checkName(name);
  }

  Tool._json({
    required this.name,
    required this.description,
    required this._parameters,
    required this.effect,
    required this._handler,
    required this._decode,
  }) : input = null,
       _encode = null {
    _checkName(name);
  }

  static final _validName = RegExp(r'^[a-zA-Z0-9_-]{1,64}$');

  /// Model APIs reject other names, some only once a request is sent.
  static void _checkName(String name) {
    if (!_validName.hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'name',
        'Must be 1 to 64 letters, digits, underscores or dashes.',
      );
    }
  }

  /// A tool whose arguments are described by a raw JSON Schema [parameters]
  /// map and passed to [handler] as decoded JSON.
  ///
  /// Seisei does not validate the arguments, so [handler] must. Prefer the
  /// typed constructor; this is for schemas that come from elsewhere, such
  /// as app actions declared by the host platform.
  static Tool<Map<String, Object?>, Object?> json({
    required String name,
    required String description,
    required Effect effect,
    required FutureOr<Object?> Function(Map<String, Object?> arguments) handler,
    Map<String, Object?> parameters = const {},
  }) {
    return Tool._json(
      name: name,
      description: description,
      parameters: parameters,
      effect: effect,
      handler: handler,
      decode: (json) => json,
    );
  }

  /// Stable tool name, unique within a run: 1 to 64 letters, digits,
  /// underscores or dashes.
  final String name;

  /// What the tool does, written for the model.
  final String description;

  /// Shape of the arguments the model must send, or `null` for a [Tool.json]
  /// tool.
  final ObjectSchema? input;

  /// What running the tool can do. Approval policies decide on this.
  final Effect effect;

  final I Function(Map<String, Object?> json) _decode;
  final FutureOr<O> Function(I input) _handler;
  final Object? Function(O output)? _encode;
  final Map<String, Object?> _parameters;

  /// The provider-neutral definition sent to the model.
  ToolDefinition get definition => ToolDefinition(
    name: name,
    description: description,
    parameters: _parameters,
    input: input,
  );

  /// The error result for [call] when its arguments could not be read or do
  /// not match [input], or `null` when the call can run.
  ///
  /// A `Run` checks this before it asks the user to approve a call.
  ToolResult? check(ToolCall call) {
    if (call.argumentsError case final error?) {
      return _invalidArguments(call, [error]);
    }
    final input = this.input;
    if (input == null) return null;
    try {
      final errors = input.validate(input.dropAbsentNulls(call.arguments));
      if (errors.isEmpty) return null;
      return _invalidArguments(call, [
        for (final error in errors) '$error: ${error.message}',
      ]);
    } on Object catch (error) {
      return _failed(call, error);
    }
  }

  ToolResult _invalidArguments(ToolCall call, List<String> details) =>
      _error(call, {'error': 'invalid_arguments', 'details': details});

  ToolResult _failed(ToolCall call, Object error) =>
      _error(call, {'error': 'failed', 'message': '$error'});

  ToolResult _error(ToolCall call, Object? content) => ToolResult(
    callId: call.id,
    name: name,
    content: content,
    isError: true,
  );

  /// Validates and decodes [call]'s arguments, runs the handler and returns
  /// the result for the model.
  ///
  /// Never throws: bad arguments, anything the decoder or handler throws,
  /// and output that is not JSON-compatible come back as a [ToolResult] with
  /// [ToolResult.isError] set.
  Future<ToolResult> invoke(ToolCall call) async {
    if (check(call) case final error?) return error;
    try {
      final arguments =
          input?.dropAbsentNulls(call.arguments) ?? call.arguments;
      final output = await _handler(
        _decode(arguments as Map<String, Object?>),
      );
      final encode = _encode;
      // Keeps the JSON itself, so that the model, the log and a saved chat all
      // have the same result, whatever the app does with its object later.
      final content = jsonDecode(
        jsonEncode(encode == null ? output : encode(output)),
      );
      return ToolResult(callId: call.id, name: name, content: content);
    } on Object catch (error) {
      return _failed(call, error);
    }
  }
}

/// App-defined tool callable by a provider.
@immutable
final class ToolDefinition {
  /// Creates a tool definition.
  const ToolDefinition({
    required this.name,
    required this.description,
    this.parameters = const {},
    this.input,
  });

  /// Stable tool name.
  final String name;

  /// Human-readable description.
  final String description;

  /// JSON-compatible parameter schema.
  final Map<String, Object?> parameters;

  /// The typed argument schema that [parameters] was made from, when the
  /// tool has one (a typed `Tool`). Providers that build their own schema
  /// from it, such as `EmulatedTools`, prefer it to [parameters].
  final ObjectSchema? input;
}

/// A tool call requested by a model.
@immutable
final class ToolCall {
  /// Creates a tool call.
  const ToolCall({
    required this.id,
    required this.name,
    this.arguments = const {},
    this.argumentsError,
  });

  /// Decodes a call written by [toJson].
  ///
  /// Throws a [DecodeException] when a field is missing or has the wrong
  /// type.
  factory ToolCall.fromJson(Map<String, Object?> json) {
    _callSchema.check(json);
    return ToolCall(
      id: json['id']! as String,
      name: json['name']! as String,
      arguments: (json['arguments']! as Map).cast<String, Object?>(),
      argumentsError: json['argumentsError'] as String?,
    );
  }

  static const _callSchema = ObjectSchema(
    required: {
      'id': StringSchema(),
      'name': StringSchema(),
      'arguments': ObjectSchema(allowUnknown: true),
    },
    optional: {'argumentsError': StringSchema()},
  );

  /// Stable call identifier, used to match the [ToolResult].
  final String id;

  /// Tool name.
  final String name;

  /// JSON-compatible arguments.
  final Map<String, Object?> arguments;

  /// What was wrong with the arguments when the provider could not read them,
  /// or `null` when it could.
  ///
  /// Do not run such a call: [arguments] is what could be read, often nothing.
  /// A `Run` sends this back to the model, and `Tool.invoke` returns it as an
  /// error result.
  final String? argumentsError;

  /// This call as JSON.
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'arguments': arguments,
    'argumentsError': ?argumentsError,
  };

  @override
  bool operator ==(Object other) {
    return other is ToolCall &&
        other.id == id &&
        other.name == name &&
        other.argumentsError == argumentsError &&
        jsonEquals(other.arguments, arguments);
  }

  @override
  int get hashCode => Object.hash(id, name, jsonHash(arguments));

  @override
  String toString() => 'ToolCall($id $name ${jsonEncode(arguments)})';
}

/// The result of running a [ToolCall], sent back to the model in a
/// `GenerationMessage.toolResult`.
@immutable
final class ToolResult {
  /// Creates a result for the call with [callId].
  ///
  /// [content] must be JSON-compatible. Set [isError] when the tool failed or
  /// was rejected, so the model can recover instead of trusting [content].
  const ToolResult({
    required this.callId,
    required this.name,
    required this.content,
    this.isError = false,
  });

  /// Decodes a result written by [toJson].
  ///
  /// Throws a [DecodeException] when a field is missing or has the wrong
  /// type.
  factory ToolResult.fromJson(Map<String, Object?> json) {
    _resultSchema.check(json);
    return ToolResult(
      callId: json['callId']! as String,
      name: json['name']! as String,
      content: json['content'],
      isError: json['isError']! as bool,
    );
  }

  static const _resultSchema = ObjectSchema(
    required: {
      'callId': StringSchema(),
      'name': StringSchema(),
      'content': AnyJsonSchema(),
      'isError': BooleanSchema(),
    },
  );

  /// [ToolCall.id] of the call this answers.
  final String callId;

  /// [ToolCall.name] of the call this answers.
  final String name;

  /// JSON-compatible result.
  final Object? content;

  /// Whether the tool failed or was rejected.
  final bool isError;

  /// [content] as text, the way most providers send tool results.
  String get contentText {
    final value = content;
    return value is String ? value : jsonEncode(value);
  }

  /// This result as JSON.
  Map<String, Object?> toJson() => {
    'callId': callId,
    'name': name,
    'content': content,
    'isError': isError,
  };

  @override
  bool operator ==(Object other) {
    return other is ToolResult &&
        other.callId == callId &&
        other.name == name &&
        other.isError == isError &&
        jsonEquals(other.content, content);
  }

  @override
  int get hashCode => Object.hash(callId, name, isError, jsonHash(content));

  @override
  String toString() => 'ToolResult($callId $name: $contentText)';
}
