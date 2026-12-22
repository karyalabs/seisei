import 'dart:convert';

import 'package:kiso/kiso.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/output.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';

/// Decodes model replies for provider implementations.
///
/// Every provider ends a request the same way: check the reply against
/// [GenerationRequest.schema], hand it to [GenerationRequest.decode], and
/// report anything that goes wrong as a [SeiseiException]. These methods do
/// that, so a decoder that throws, even a `TypeError` from a bad cast, never
/// escapes a provider as an untyped error.
extension ReplyDecoding<T> on GenerationRequest<T> {
  /// Decodes a reply the provider has as [text].
  ///
  /// With a [schema] the text is parsed as JSON first. Pass the reply's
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
      return jsonDecode(text ?? '');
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

/// Reads the arguments of a call to [tool] from the JSON text [source] a
/// model wrote. Empty text means no arguments.
///
/// Fails with [SeiseiErrorCode.decodeFailed] when it is not a JSON object.
JsonMap parseToolArguments(String tool, String source) {
  if (source.trim().isEmpty) return const {};
  try {
    if (jsonDecode(source) case final JsonMap arguments) return arguments;
  } on FormatException catch (error) {
    throw SeiseiException(
      SeiseiErrorCode.decodeFailed,
      'Arguments for tool "$tool" are not valid JSON: ${error.message}',
      source: source,
    );
  }
  throw SeiseiException(
    SeiseiErrorCode.decodeFailed,
    'Arguments for tool "$tool" are not a JSON object.',
    source: source,
  );
}
