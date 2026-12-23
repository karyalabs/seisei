// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'review.dart';

// **************************************************************************
// SchemaGenerator
// **************************************************************************

// ignore_for_file: type=lint

final _$ReviewSchema = ObjectSchema(
  name: 'Review',
  description: 'A review that refers to schemas declared in another library.',
  required: {
    'reviewer': Author.schema,
    'verdict': StringSchema(oneOf: ['draft', 'published']),
    'headline': StringSchema(
      pattern: '[^.]\$',
      description: 'One line, without a full stop.',
    ),
  },
  optional: {
    'stars': IntegerSchema(),
    'note': TaggedSchema('kind', Message.variants).nullable(),
  },
);

Review _$ReviewFromJson(Map<String, Object?> json) => Review(
  Author.fromJson((json['reviewer']! as Map).cast<String, Object?>()),
  verdict: Status.values.byName(json['verdict']! as String),
  headline: json['headline']! as String,
  stars: switch (json['stars']) {
    null => Review._defaultStars,
    final value => (value as num).toInt(),
  },
  note: switch (json['note']) {
    null => null,
    final value => Message.fromJson((value as Map).cast<String, Object?>()),
  },
);
