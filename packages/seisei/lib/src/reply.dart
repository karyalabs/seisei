import 'dart:convert';

import 'package:kiso/kiso.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/output.dart';
import 'package:seisei/src/partial_json.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';
import 'package:seisei/src/tool.dart';

/// Decodes model replies for provider implementations.
///
/// Every provider ends a request the same way: check the reply against
/// [GenerationRequest.schema], hand it to [GenerationRequest.decode], and
/// report anything that goes wrong as a [SeiseiException]. These methods do
/// that, so a decoder that throws, even a `TypeError` from a bad cast, never
/// escapes a provider as an untyped error.
extension ReplyDecoding<T> on GenerationRequest<T> {
  /// Turns a finished reply into a response: its [text], decoded, or the
  /// [toolCalls] the model made.
  ///
  /// Next to tool calls, text is only decoded for a free-form request; a
  /// model that calls tools has not written its structured answer yet.
  ///
  /// Fails instead of passing on a reply that is not whole:
  ///
  /// - with [SeiseiErrorCode.truncated] when [finishReason] is
  ///   [FinishReason.length] and the reply calls tools, since the arguments
  ///   may be cut off, or has no text at all;
  /// - with [SeiseiErrorCode.refused] when a content filter stopped a reply
  ///   that calls tools or has no text.
  GenerationResponse<T> buildResponse({
    required String providerId,
    required String? text,
    List<ToolCall> toolCalls = const [],
    FinishReason? finishReason,
    GenerationUsage? usage,
    Object? rawValue,
    Map<String, Object?> metadata = const {},
  }) {
    final hasText = text != null && text.isNotEmpty;
    final hasCalls = toolCalls.isNotEmpty;
    if (finishReason == FinishReason.length && (hasCalls || !hasText)) {
      throw SeiseiException(
        SeiseiErrorCode.truncated,
        hasCalls
            ? 'The reply hit the output token limit while calling tools, so '
                  'the calls may be incomplete.'
            : 'The reply hit the output token limit before any text.',
        source: rawValue,
      );
    }
    if (finishReason == FinishReason.contentFilter && (hasCalls || !hasText)) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        hasCalls
            ? 'A content filter stopped the reply while it was calling tools.'
            : 'A content filter blocked the reply.',
        source: rawValue,
      );
    }
    if (hasCalls && (schema != null || !hasText)) {
      return GenerationResponse<T>.toolCalls(
        toolCalls: toolCalls,
        providerId: providerId,
        finishReason: finishReason ?? FinishReason.toolCalls,
        usage: usage,
        rawValue: rawValue,
        metadata: metadata,
      );
    }
    return GenerationResponse<T>(
      value: decodeText(text, finishReason: finishReason),
      toolCalls: toolCalls,
      providerId: providerId,
      finishReason: finishReason,
      usage: usage,
      rawValue: rawValue,
      metadata: metadata,
    );
  }

  /// Decodes a reply the provider has as [text].
  ///
  /// With a [schema] the text is parsed as JSON first. Models without
  /// constrained output may put a code fence or a sentence around the object;
  /// only the object counts. Pass the reply's
  /// [finishReason]: a reply that hit the output limit and cannot be decoded
  /// fails with [SeiseiErrorCode.truncated] instead of
  /// [SeiseiErrorCode.decodeFailed].
  T decodeText(String? text, {FinishReason? finishReason}) {
    try {
      return decodeValue(schema == null ? text : _parse(text));
    } on SeiseiException catch (error) {
      if (finishReason != FinishReason.length ||
          error.code != SeiseiErrorCode.decodeFailed) {
        rethrow;
      }
      throw SeiseiException(
        SeiseiErrorCode.truncated,
        'The reply hit the output token limit before it was complete: '
        '${error.message}',
        source: error,
      );
    }
  }

  /// Decodes a reply the provider already has as a value: text for a
  /// free-form request, JSON for one with a [schema].
  ///
  /// With a [schema] the value is checked with [SchemaOutput.checkOutput]
  /// and the decoder gets the checked object. Fails with
  /// [SeiseiErrorCode.decodeFailed].
  T decodeValue(Object? value) {
    final checked = schema == null ? value : schema!.checkOutput(value);
    try {
      return decode(checked);
    } on SeiseiException {
      rethrow;
    } on Object catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The response decoder failed: $error',
        source: error,
      );
    }
  }

  /// Decodes a [snapshot] of a structured reply that is still streaming, or
  /// returns `null` while the decoder cannot read it yet.
  T? decodePartial(Object? snapshot) {
    try {
      return decode(snapshot);
    } on Object {
      return null;
    }
  }

  Object? _parse(String? text) {
    try {
      return _decodeObject(text ?? '');
    } on FormatException catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The ${schema?.name ?? 'structured'} response is not valid JSON: '
        '${error.message}',
        source: text,
      );
    }
  }
}

/// The JSON in [text], or else the first object in it, read as a
/// [PartialJsonParser] previews it while it streams.
Object? _decodeObject(String text) {
  try {
    return _decodeJson(text);
  } on FormatException {
    var start = text.indexOf('{');
    if (start < 0) rethrow;
    final parser = PartialJsonParser();
    for (
      var end = text.indexOf('}', start);
      end >= 0;
      end = text.indexOf('}', start)
    ) {
      parser.write(text.substring(start, end + 1));
      if (parser.isDone) return parser.preview();
      start = end + 1;
    }
    rethrow;
  }
}

/// Decodes [text] and rejects numbers too large for a double, which Dart
/// reads as infinity and cannot write as JSON again.
Object? _decodeJson(String text) {
  final json = jsonDecode(text);
  if (!isJson(json)) throw const FormatException('A number is out of range.');
  return json;
}

/// The call to the tool [name] whose [arguments] a model wrote as JSON text.
/// Empty text means no arguments.
///
/// Text that is not a JSON object is a [ToolCall.argumentsError], so a run can
/// tell the model. Fails with [SeiseiErrorCode.truncated] when [finishReason]
/// says the reply was cut off.
ToolCall parseToolCall({
  required String id,
  required String name,
  required String arguments,
  FinishReason? finishReason,
}) {
  if (arguments.trim().isEmpty) return ToolCall(id: id, name: name);
  String problem;
  try {
    if (_decodeJson(arguments) case final JsonMap decoded) {
      return ToolCall(id: id, name: name, arguments: decoded);
    }
    problem = 'The arguments are not a JSON object.';
  } on FormatException catch (error) {
    if (finishReason == FinishReason.length) {
      throw SeiseiException(
        SeiseiErrorCode.truncated,
        'The reply hit the output token limit inside the arguments for tool '
        '"$name".',
        source: arguments,
      );
    }
    problem = 'The arguments are not valid JSON: ${error.message}';
  }
  return ToolCall(id: id, name: name, argumentsError: problem);
}
