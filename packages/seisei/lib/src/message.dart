import 'package:kiso/kiso.dart';
import 'package:meta/meta.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/tool.dart';

/// Who wrote a [GenerationMessage].
enum GenerationRole {
  /// The app's own instructions to the model, such as its persona or rules.
  system,

  /// The person using the app.
  user,

  /// The model, in an earlier turn.
  assistant,

  /// The result of a tool the model called.
  tool,
}

/// One turn of a conversation sent with a generation request.
///
/// Build messages with the named constructors. Content is text for now;
/// other segment types, such as images, are planned as additional fields.
@immutable
final class GenerationMessage {
  /// A system message with the app's [text] instructions.
  const GenerationMessage.system(String this.text)
    : role = GenerationRole.system,
      toolCalls = const [],
      toolResult = null;

  /// A user message.
  const GenerationMessage.user(String this.text)
    : role = GenerationRole.user,
      toolCalls = const [],
      toolResult = null;

  /// An earlier model reply, with the [toolCalls] it made, if any.
  const GenerationMessage.assistant({this.text, this.toolCalls = const []})
    : role = GenerationRole.assistant,
      toolResult = null;

  /// The result of a tool call, sent back so the model can continue.
  const GenerationMessage.toolResult(ToolResult this.toolResult)
    : role = GenerationRole.tool,
      text = null,
      toolCalls = const [];

  /// Decodes a message written by [toJson].
  ///
  /// Decoding is strict: an unknown `role`, a missing or mistyped field, or
  /// a field the role does not take throws a [DecodeException] with a JSON
  /// Pointer into [json].
  factory GenerationMessage.fromJson(Map<String, Object?> json) {
    final role = json['role'];
    switch (role) {
      case 'system' || 'user':
        _textSchema.check(json);
        final text = json['text']! as String;
        return role == 'system'
            ? GenerationMessage.system(text)
            : GenerationMessage.user(text);
      case 'assistant':
        _assistantSchema.check(json);
        final calls = (json['toolCalls'] as List<Object?>?) ?? const [];
        return GenerationMessage.assistant(
          text: json['text'] as String?,
          toolCalls: [
            for (var i = 0; i < calls.length; i++)
              _under(
                '/toolCalls/$i',
                () => ToolCall.fromJson((calls[i]! as Map).cast()),
              ),
          ],
        );
      case 'tool':
        _toolSchema.check(json);
        return GenerationMessage.toolResult(
          _under(
            '/result',
            () => ToolResult.fromJson((json['result']! as Map).cast()),
          ),
        );
      default:
        throw DecodeException(
          'Unknown message role "$role".',
          path: '/role',
          source: json,
        );
    }
  }

  static const _textSchema = ObjectSchema(
    required: {'role': StringSchema(), 'text': StringSchema()},
  );

  static const _assistantSchema = ObjectSchema(
    required: {'role': StringSchema()},
    optional: {
      'text': StringSchema(),
      'toolCalls': ListSchema(ObjectSchema(allowUnknown: true)),
    },
  );

  static const _toolSchema = ObjectSchema(
    required: {
      'role': StringSchema(),
      'result': ObjectSchema(allowUnknown: true),
    },
  );

  /// Who wrote this message.
  final GenerationRole role;

  /// Text content, `null` for tool results and for assistant turns that only
  /// call tools.
  final String? text;

  /// Tool calls the model made in an assistant turn.
  final List<ToolCall> toolCalls;

  /// The tool result carried by a [GenerationRole.tool] message.
  final ToolResult? toolResult;

  /// This message as JSON: a `role` (`system`, `user`, `assistant` or
  /// `tool`) and the fields that role uses (`text`, `toolCalls`, `result`).
  /// Absent fields are left out.
  Map<String, Object?> toJson() => {
    'role': role.name,
    'text': ?text,
    if (toolCalls.isNotEmpty)
      'toolCalls': [for (final call in toolCalls) call.toJson()],
    if (toolResult case final result?) 'result': result.toJson(),
  };

  @override
  bool operator ==(Object other) {
    return other is GenerationMessage &&
        other.role == role &&
        other.text == text &&
        _listEquals(other.toolCalls, toolCalls) &&
        other.toolResult == toolResult;
  }

  @override
  int get hashCode =>
      Object.hash(role, text, Object.hashAll(toolCalls), toolResult);

  @override
  String toString() => 'GenerationMessage(${role.name}: ${text ?? toolResult})';
}

/// Provider-neutral sampling options.
///
/// Every provider honours [temperature] and [maxOutputTokens] when it can.
/// [stopSequences] and [seed] need [ModelCapability.stopSequences] and
/// [ModelCapability.seed]; a request that sets them is only routed to
/// providers that report those capabilities.
@immutable
final class GenerationOptions {
  /// Creates generation options. Unset fields use the provider's defaults.
  const GenerationOptions({
    this.temperature,
    this.maxOutputTokens,
    this.stopSequences = const [],
    this.seed,
  });

  /// Sampling temperature, usually from 0 (most deterministic) to 2.
  final double? temperature;

  /// Most tokens the model may generate in its reply.
  final int? maxOutputTokens;

  /// Sequences that end generation when the model produces them.
  final List<String> stopSequences;

  /// Seed for reproducible sampling, where the provider supports it.
  final int? seed;

  /// Whether no option is set.
  bool get isEmpty =>
      temperature == null &&
      maxOutputTokens == null &&
      stopSequences.isEmpty &&
      seed == null;

  @override
  bool operator ==(Object other) {
    return other is GenerationOptions &&
        other.temperature == temperature &&
        other.maxOutputTokens == maxOutputTokens &&
        _listEquals(other.stopSequences, stopSequences) &&
        other.seed == seed;
  }

  @override
  int get hashCode => Object.hash(
    temperature,
    maxOutputTokens,
    Object.hashAll(stopSequences),
    seed,
  );
}

/// Runs [decode], putting [path] in front of any [DecodeException] path.
T _under<T>(String path, T Function() decode) {
  try {
    return decode();
  } on DecodeException catch (error) {
    throw error.under(path);
  }
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
