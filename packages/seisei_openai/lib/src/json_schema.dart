import 'package:seisei/seisei.dart';

/// Encodes [ObjectSchema]s as OpenAI `json_schema` response formats.
///
/// Nested objects are inlined rather than placed under `$defs`, because
/// several OpenAI-compatible servers only support local, inline schemas.
final class OpenAiJsonSchemaEncoder {
  /// Creates an encoder.
  ///
  /// With [strict] set, the encoder follows OpenAI structured output rules:
  /// every object lists all of its properties as required and sets
  /// `additionalProperties` to false, and optional fields accept `null`
  /// instead. `ObjectSchema.checkOutput` reads
  /// those `null`s as absent.
  const OpenAiJsonSchemaEncoder({this.strict = true});

  /// Whether to emit an OpenAI strict-mode schema.
  final bool strict;

  /// The schema the model is asked to follow: [schema] itself, or in
  /// [strict] mode a copy whose optional fields are required and nullable.
  ObjectSchema wireSchema(ObjectSchema schema) =>
      strict ? _strictObject(schema) : schema;

  /// Encodes [schema] as a JSON Schema object.
  Map<String, Object?> encodeSchema(ObjectSchema schema) =>
      wireSchema(schema).toJsonSchema();

  /// Encodes [schema] as a chat completions `response_format` value.
  Map<String, Object?> encodeResponseFormat(ObjectSchema schema) {
    return {
      'type': 'json_schema',
      'json_schema': {
        'name': responseFormatName(schema.name ?? ''),
        'strict': strict,
        'schema': encodeSchema(schema),
      },
    };
  }

  /// Returns a response format name allowed by OpenAI for [schemaName].
  ///
  /// Names may only contain letters, digits, underscores, and dashes, and
  /// are at most 64 characters long.
  static String responseFormatName(String schemaName) {
    final sanitized = schemaName.replaceAll(RegExp('[^A-Za-z0-9_-]'), '_');
    if (sanitized.isEmpty) {
      return 'response';
    }
    return sanitized.length > 64 ? sanitized.substring(0, 64) : sanitized;
  }
}

ObjectSchema _strictObject(ObjectSchema schema) {
  final optional = {
    for (final MapEntry(:key, :value) in schema.optional.entries)
      key: _nullable(_strict(value)),
  };
  return ObjectSchema(
    required: {
      for (final MapEntry(:key, :value) in schema.required.entries)
        key: _strict(value),
      ...optional,
    },
    allowUnknown: schema.allowUnknown,
    name: schema.name,
    description: schema.description,
  );
}

Schema _nullable(Schema schema) =>
    schema.accepts(null) ? schema : schema.nullable();

Schema _strict(Schema schema) => switch (schema) {
  ObjectSchema() => _strictObject(schema),
  ListSchema() => ListSchema(
    _strict(schema.items),
    minItems: schema.minItems,
    maxItems: schema.maxItems,
    description: schema.description,
  ),
  AnyOfSchema() => AnyOfSchema([
    for (final variant in schema.variants) _strict(variant),
  ], description: schema.description),
  TaggedSchema() => TaggedSchema(schema.tag, {
    for (final MapEntry(:key, :value) in schema.variants.entries)
      key: _strictObject(value),
  }, description: schema.description),
  StringSchema() ||
  NumberSchema() ||
  BooleanSchema() ||
  NullSchema() ||
  AnyJsonSchema() => schema,
};
