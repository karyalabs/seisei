import 'dart:convert';

import 'package:seisei/seisei.dart';

/// Prompts a model without native schema support for JSON that matches an
/// [ObjectSchema], and finds the JSON in its reply.
///
/// The model is not constrained while decoding: the schema travels in the
/// prompt as JSON Schema, so the reply still has to be validated.
final class JsonStructuredOutput {
  /// Creates a structured output helper for [schema].
  const JsonStructuredOutput(this.schema);

  /// Shape the reply must take.
  final ObjectSchema schema;

  /// Returns the preamble that asks for one JSON object matching [schema].
  String preamble() {
    return 'Reply with one JSON object and nothing else: no prose and no '
        'Markdown code fence. The object must match this JSON Schema:\n'
        '${jsonEncode(schema.toJsonSchema())}';
  }

  /// Returns a follow-up preamble after [previousReply] failed with
  /// [problem], for one retry.
  String retryPreamble(String previousReply, String problem) {
    return '${preamble()}\n\nYour previous reply was rejected ($problem):\n'
        '$previousReply\nReply again with a corrected JSON object.';
  }

  /// The JSON object in [text], without a Markdown code fence or prose
  /// around it, or [text] when it holds none.
  String extractObject(String text) {
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end < start) return text.trim();
    return text.substring(start, end + 1);
  }
}
