import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:kiso/kiso.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/message.dart';
import 'package:seisei/src/observe.dart';
import 'package:seisei/src/output.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/provider_availability.dart';
import 'package:seisei/src/reply.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';
import 'package:seisei/src/retry.dart';
import 'package:seisei/src/router.dart';
import 'package:seisei/src/tool.dart';

/// Gives tool calling and conversations to a provider that only has
/// structured output, such as an on-device model.
///
/// A request with tools goes to [inner] as one structured generation whose
/// reply is a single step: call one of the tools with its arguments, or
/// answer. A call comes back as [GenerationResponse.toolCalls], so
/// `SeiseiClient.run` drives the tools as it does on any provider. When
/// [inner] has no [ModelCapability.multiTurn], the conversation (earlier
/// turns, tool calls and their results) is written out as one transcript
/// prompt; instructions and system messages stay as they are.
///
/// When [inner] already reports [ModelCapability.toolCalling], requests go
/// to it unchanged, so wrapping a provider is always safe. Wrap the
/// providers of a `SeiseiRouter` rather than the router, which reports what
/// any one of them can do; `router.withEmulatedTools()` does that.
///
/// ```dart
/// final client = SeiseiClient(
///   provider: AppleFoundationModelsProvider(backend: backend)
///       .withEmulatedTools(),
/// );
/// final run = client.run(request, tools: [weather]);
/// ```
///
/// Each step calls at most one tool. The tool-calling step names every
/// nested object, so the schema also suits Apple Foundation Models. A
/// typed `Tool` sends its input schema; a `Tool.json` tool's JSON Schema is
/// converted when it uses the common subset (objects, strings, numbers,
/// booleans, lists, enums), and otherwise the model writes its arguments
/// as JSON text. A tool may not be named [answerAction].
final class EmulatedTools implements SeiseiProvider {
  /// Wraps [inner].
  const EmulatedTools(this.inner);

  /// The step value that ends a run with an answer. No tool may use it as
  /// its name.
  static const answerAction = 'answer';

  /// The provider that generates each step.
  final SeiseiProvider inner;

  @override
  String get id => inner.id;

  /// [inner]'s availability, plus [ModelCapability.multiTurn], and
  /// [ModelCapability.toolCalling] when [inner] has structured generation.
  @override
  Future<ProviderAvailability> availability() async {
    final available = await inner.availability();
    if (!available.isAvailable) return available;
    final capabilities = available.capabilities;
    return ProviderAvailability.available(
      capabilities: {
        ...capabilities,
        ModelCapability.multiTurn,
        if (capabilities.contains(ModelCapability.structuredGeneration))
          ModelCapability.toolCalling,
      },
    );
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    final plan = await _plan(request);
    switch (plan) {
      case _PassThrough(:final request):
        return inner.generate(request);
      case _Emulate(:final step, :final stepRequest):
        final response = await _generateStep(step, stepRequest);
        return response.value.toResponse(response);
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    final plan = await _plan(request);
    switch (plan) {
      case _PassThrough(:final request, :final streams):
        if (streams) {
          yield* inner.stream(request);
        } else {
          final response = await inner.generate(request);
          if (response.hasValue) {
            if (response.value case final String text when text.isNotEmpty) {
              yield GenerationChunk<T>(
                providerId: response.providerId,
                delta: text,
              );
            }
          }
          yield GenerationChunk<T>.done(response);
        }
      case _Emulate(:final step, :final stepRequest, :final streams):
        GenerationResponse<_Step<T>>? last;
        if (streams) {
          try {
            await for (final chunk in inner.stream(stepRequest)) {
              if (!chunk.isDone) continue;
              final value = chunk.value;
              if (value == null) continue;
              last = GenerationResponse<_Step<T>>(
                value: value,
                providerId: chunk.providerId,
                finishReason: chunk.finishReason,
                usage: chunk.usage,
                rawValue: chunk.rawValue,
              );
            }
          } on SeiseiException catch (error) {
            last = _recover(step, error);
            if (last == null) rethrow;
          }
        } else {
          last = await _generateStep(step, stepRequest);
        }
        if (last == null) {
          throw SeiseiException(
            SeiseiErrorCode.decodeFailed,
            'Provider "${inner.id}" ended the stream without a step.',
          );
        }
        final response = last.value.toResponse(last);
        final text = last.value.text;
        if (text != null && text.isNotEmpty) {
          yield GenerationChunk<T>(
            providerId: response.providerId,
            delta: text,
          );
        }
        yield GenerationChunk<T>.done(response);
    }
  }

  Future<GenerationResponse<_Step<T>>> _generateStep<T>(
    _StepFormat step,
    GenerationRequest<_Step<T>> request,
  ) async {
    try {
      return await inner.generate(request);
    } on SeiseiException catch (error) {
      if (_recover<T>(step, error) case final recovered?) return recovered;
      rethrow;
    }
  }

  /// A step that failed only because of its tool arguments still names a call.
  /// Passing it on lets the run tell the model what was wrong, as it does with
  /// native tool calls.
  GenerationResponse<_Step<T>>? _recover<T>(
    _StepFormat step,
    SeiseiException error,
  ) {
    if (error.code != SeiseiErrorCode.decodeFailed) return null;
    final call = step.callIn(error.source, error.message);
    if (call == null) return null;
    return GenerationResponse(
      value: _Step<T>.call(call),
      providerId: inner.id,
      rawValue: error.source,
    );
  }

  Future<_Plan<T>> _plan<T>(GenerationRequest<T> request) async {
    final available = await checkAvailability(inner, request);
    if (!available.isAvailable) {
      throw SeiseiException(
        SeiseiErrorCode.providerUnavailable,
        available.reason ?? 'Provider "$id" is unavailable.',
      );
    }
    final capabilities = available.capabilities;
    final streams = capabilities.contains(ModelCapability.streaming);
    final multiTurn = capabilities.contains(ModelCapability.multiTurn);
    final emulate =
        request.tools.isNotEmpty &&
        !capabilities.contains(ModelCapability.toolCalling);
    if (!emulate) {
      if (multiTurn || !request.isMultiTurn) {
        return _PassThrough(request, streams: streams);
      }
      return _PassThrough(
        request.copyWith(
          messages: flattenConversation(request.messages),
          capabilities: _withoutEmulated(request.capabilities),
        ),
        streams: streams,
      );
    }
    final step = _StepFormat(request.tools, request.schema);
    final messages = multiTurn
        ? [for (final message in request.messages) _asText(message)]
        : flattenConversation(request.messages, tools: true);
    final stepRequest = GenerationRequest<_Step<T>>.conversation(
      messages: messages,
      decode: (raw) => step.decode(raw, request),
      instructions: [
        ?request.instructions,
        step.instructions,
      ].join('\n\n'),
      schema: step.schema,
      options: request.options,
      capabilities: _withoutEmulated(request.capabilities),
      privacyPolicy: request.privacyPolicy,
      metadata: request.metadata,
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    return _Emulate(step, stepRequest, streams: streams);
  }

  /// Writes [messages] as one user message holding the whole conversation,
  /// with system messages kept ahead of it.
  ///
  /// A single user turn is returned as it is. Tool calls and results become
  /// lines of the transcript. Images move to the new message, in order, and
  /// the transcript marks where each one was. Set [tools] when the reply is a
  /// tool step, so the closing line asks for the next step.
  static List<GenerationMessage> flattenConversation(
    List<GenerationMessage> messages, {
    bool tools = false,
  }) {
    final turns = messages
        .where((message) => message.role != GenerationRole.system)
        .toList();
    if (turns.length == 1 && turns.single.role == GenerationRole.user) {
      return messages;
    }
    final transcript = StringBuffer('Conversation so far:\n');
    final images = <GenerationImage>[];
    for (final turn in turns) {
      transcript.writeln(
        [
          _line(turn),
          for (final image in turn.images)
            '[image ${(images..add(image)).length}]',
        ].join(' '),
      );
    }
    transcript.write(
      tools ? '\nChoose the next step.' : "\nWrite the assistant's next reply.",
    );
    return [
      ...messages.where((message) => message.role == GenerationRole.system),
      GenerationMessage.user(transcript.toString(), images: images),
    ];
  }
}

/// Adds [EmulatedTools] to any provider.
extension EmulatedToolsProvider on SeiseiProvider {
  /// This provider with tool calling and conversations emulated over its
  /// structured output. See [EmulatedTools].
  ///
  /// A `SeiseiRouter` comes back with each of its providers wrapped, also
  /// when it is inside `withRetry` or `observe`.
  SeiseiProvider withEmulatedTools() => switch (this) {
    final EmulatedTools wrapped => wrapped,
    final SeiseiRouter router => SeiseiRouter(
      [for (final provider in router.providers) provider.withEmulatedTools()],
      id: router.id,
      allowCloudFallback: router.allowCloudFallback,
      onDecision: router.onDecision,
    ),
    RetryingProvider(:final inner, :final policy) when isRouter(inner) =>
      RetryingProvider(inner.withEmulatedTools(), policy),
    ObservedProvider(:final inner, :final onEvent) when isRouter(inner) =>
      ObservedProvider(inner.withEmulatedTools(), onEvent),
    _ => EmulatedTools(this),
  };
}

Set<ModelCapability> _withoutEmulated(Set<ModelCapability> capabilities) => {
  for (final capability in capabilities)
    if (capability != ModelCapability.toolCalling &&
        capability != ModelCapability.multiTurn)
      capability,
};

String _line(GenerationMessage message) {
  switch (message.role) {
    case GenerationRole.system:
      return 'System: ${message.text ?? ''}';
    case GenerationRole.user:
      return 'User: ${message.text ?? ''}';
    case GenerationRole.assistant:
      return [
        if (message.text case final text? when text.isNotEmpty)
          'Assistant: $text',
        for (final call in message.toolCalls)
          'Assistant called ${call.name} ${jsonEncode(call.arguments)}',
      ].join('\n');
    case GenerationRole.tool:
      final result = message.toolResult!;
      final label = result.isError ? 'failed' : 'returned';
      return '${result.name} $label: ${result.contentText}';
  }
}

/// [message] with tool calls and results written as text, for a provider
/// that takes conversations but not tool messages.
GenerationMessage _asText(GenerationMessage message) {
  return switch (message.role) {
    GenerationRole.assistant when message.toolCalls.isNotEmpty =>
      GenerationMessage.assistant(text: _line(message)),
    GenerationRole.tool => GenerationMessage.user(_line(message)),
    _ => message,
  };
}

sealed class _Plan<T> {}

final class _PassThrough<T> extends _Plan<T> {
  _PassThrough(this.request, {required this.streams});

  final GenerationRequest<T> request;
  final bool streams;
}

final class _Emulate<T> extends _Plan<T> {
  _Emulate(this.step, this.stepRequest, {required this.streams});

  final _StepFormat step;
  final GenerationRequest<_Step<T>> stepRequest;
  final bool streams;
}

/// One decoded step: a tool call, or the decoded answer.
final class _Step<T> {
  _Step.call(ToolCall this.call) : value = null, text = null, answered = false;

  _Step.answer(this.value, {this.text}) : call = null, answered = true;

  final ToolCall? call;
  final T? value;
  final String? text;
  final bool answered;

  GenerationResponse<T> toResponse(GenerationResponse<Object?> step) {
    if (!answered) {
      return GenerationResponse<T>.toolCalls(
        toolCalls: [call!],
        providerId: step.providerId,
        usage: step.usage,
        rawValue: step.rawValue,
        metadata: step.metadata,
      );
    }
    return GenerationResponse<T>(
      value: value as T,
      providerId: step.providerId,
      finishReason: step.finishReason ?? FinishReason.stop,
      usage: step.usage,
      rawValue: step.rawValue,
      metadata: step.metadata,
    );
  }
}

/// The step schema, the tool-choice instructions, and the step decoder for
/// one set of tools.
final class _StepFormat {
  _StepFormat(List<ToolDefinition> tools, ObjectSchema? output)
    : _textAnswer = output == null {
    final variants = <String, ObjectSchema>{};
    for (final tool in tools) {
      if (tool.name == EmulatedTools.answerAction) {
        throw const SeiseiException(
          SeiseiErrorCode.unsupportedCapability,
          'A tool may not be named "${EmulatedTools.answerAction}" when '
          'tools are emulated.',
        );
      }
      final arguments = _ToolArguments.of(tool);
      _arguments[tool.name] = arguments;
      variants[tool.name] = ObjectSchema(
        name: 'Call',
        required: {'arguments': ?arguments.schema},
      );
    }
    variants[EmulatedTools.answerAction] = ObjectSchema(
      name: 'Final',
      required: {
        'answer': output == null
            ? const StringSchema()
            : _named(output, output.name ?? 'Answer'),
      },
    );
    schema = ObjectSchema(
      name: 'ToolStep',
      required: {'step': TaggedSchema('action', variants)},
    );
    instructions = [
      _intro,
      'Tools:',
      for (final tool in tools) '- ${tool.name}: ${tool.description}',
    ].join('\n');
  }

  static const _intro =
      'You can call tools. Reply with one step: set action to a tool name '
      'and give its arguments, or set action to '
      '"${EmulatedTools.answerAction}" and give the answer. Call a tool only '
      'when you need its result; answer once you have what you need.';

  final bool _textAnswer;
  final _arguments = <String, _ToolArguments>{};
  late final ObjectSchema schema;
  late final String instructions;

  /// The tool call in [raw], a step that was rejected because of [problem],
  /// or `null` when it holds none.
  ToolCall? callIn(Object? raw, String problem) {
    if (raw case {
      'step':
          {'action': final String action} && final Map<Object?, Object?> step,
    }) {
      if (action == EmulatedTools.answerAction) return null;
      return _arguments[action]?.read(
            action,
            step['arguments'],
            problem: problem,
          ) ??
          ToolCall(id: _newCallId(), name: action, argumentsError: problem);
    }
    return null;
  }

  _Step<T> decode<T>(Object? raw, GenerationRequest<T> request) {
    final step = schema.checkOutput(raw)['step']! as Map;
    final action = step['action']! as String;
    if (action == EmulatedTools.answerAction) {
      final answer = step['answer'];
      return _Step.answer(
        request.decode(answer),
        text: _textAnswer ? answer as String? : null,
      );
    }
    return _Step.call(_arguments[action]!.read(action, step['arguments']));
  }
}

/// A random id, unique in a conversation even when its older messages were
/// left out of the request.
String _newCallId() {
  String part() =>
      _random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0');
  return 'call_${part()}${part()}';
}

final _random = Random();

/// How one tool's arguments appear in the step, and how they come back.
final class _ToolArguments {
  _ToolArguments(this.schema, {this.asText = false});

  factory _ToolArguments.of(ToolDefinition tool) {
    final typed = tool.input;
    if (typed == null && _takesNoArguments(tool.parameters)) {
      return _ToolArguments(null);
    }
    final input =
        typed ?? _fromJsonSchema(tool.parameters, '${tool.name}_args');
    final hasFields =
        input is ObjectSchema &&
        (input.required.isNotEmpty || input.optional.isNotEmpty);
    if (input is ObjectSchema && (hasFields || !input.allowUnknown)) {
      if (!hasFields) return _ToolArguments(null);
      return _ToolArguments(_named(input, input.name ?? '${tool.name}_args'));
    }
    return _ToolArguments(
      StringSchema(
        description:
            'The arguments as a JSON object matching '
            '${jsonEncode(tool.parameters)}',
      ),
      asText: true,
    );
  }

  /// The `arguments` field, or `null` when the tool takes none.
  final Schema? schema;

  /// Whether the model writes the arguments as JSON text.
  final bool asText;

  /// The call to [tool] with the arguments [raw], where [problem] is why the
  /// step was rejected, if it was.
  ToolCall read(String tool, Object? raw, {String? problem}) {
    final id = _newCallId();
    switch (raw) {
      case null when schema == null:
        return ToolCall(id: id, name: tool);
      // Models that should write text may write the object itself.
      case final Map<Object?, Object?> object:
        return ToolCall(
          id: id,
          name: tool,
          arguments: object.cast<String, Object?>(),
          argumentsError: asText ? null : problem,
        );
      case final String text when asText:
        return parseToolCall(id: id, name: tool, arguments: text);
      default:
        return ToolCall(id: id, name: tool, argumentsError: problem);
    }
  }
}

ObjectSchema _named(ObjectSchema schema, String name) {
  if (schema.name == name) return schema;
  return ObjectSchema(
    required: schema.required,
    optional: schema.optional,
    allowUnknown: schema.allowUnknown,
    name: name,
    description: schema.description,
  );
}

/// Whether [parameters] name no argument and do not invite any others.
bool _takesNoArguments(Map<String, Object?> parameters) {
  final properties = parameters['properties'];
  return (properties == null || (properties is Map && properties.isEmpty)) &&
      (parameters['type'] == null || parameters['type'] == 'object') &&
      !_isOpen(parameters) &&
      !_composed.any(parameters.containsKey);
}

/// Whether the object schema [json] asks for fields it does not name.
bool _isOpen(Map<Object?, Object?> json) =>
    json['additionalProperties'] == true || json['additionalProperties'] is Map;

/// Keywords that change what a schema accepts and have no [Schema] form.
const _composed = ['anyOf', 'oneOf', 'allOf', 'not', 'const', r'$ref'];

/// Converts the common subset of JSON Schema to a [Schema], naming nested
/// objects after [name]. Returns `null` for anything outside it.
Schema? _fromJsonSchema(Object? json, String name) {
  if (json is! Map || _composed.any(json.containsKey)) return null;
  final description = json['description'] as String?;
  final enumValues = json['enum'];
  if (enumValues is List) {
    if (enumValues.isEmpty || enumValues.any((value) => value is! String)) {
      return null;
    }
    return StringSchema(
      oneOf: enumValues.cast<String>(),
      description: description,
    );
  }
  num? number(String key) => json[key] is num ? json[key] as num : null;
  switch (json['type']) {
    case 'string':
      return StringSchema(
        pattern: json['pattern'] as String?,
        description: description,
      );
    case 'integer':
      return IntegerSchema(
        minimum: number('minimum'),
        maximum: number('maximum'),
        description: description,
      );
    case 'number':
      return NumberSchema(
        minimum: number('minimum'),
        maximum: number('maximum'),
        description: description,
      );
    case 'boolean':
      return BooleanSchema(description: description);
    case 'array':
      final items = _fromJsonSchema(json['items'], '${name}_item');
      if (items == null) return null;
      return ListSchema(
        items,
        minItems: number('minItems')?.toInt(),
        maxItems: number('maxItems')?.toInt(),
        description: description,
      );
    case 'object':
      final properties = json['properties'] ?? const <String, Object?>{};
      final requiredNames = json['required'] ?? const <Object?>[];
      if (properties is! Map || requiredNames is! List) return null;
      if (_isOpen(json)) return null;
      if (properties.isEmpty && json['additionalProperties'] != false) {
        return null;
      }
      if (!requiredNames.every(properties.containsKey)) return null;
      final required = <String, Schema>{};
      final optional = <String, Schema>{};
      for (final MapEntry(:key, :value) in properties.entries) {
        final field = _fromJsonSchema(value, '${name}_$key');
        if (field == null) return null;
        (requiredNames.contains(key) ? required : optional)['$key'] = field;
      }
      return ObjectSchema(
        required: required,
        optional: optional,
        name: name,
        description: description,
      );
    default:
      return null;
  }
}
