import 'package:seisei/seisei.dart';

import 'draft.dart';

part 'review.g.dart';

/// A review that refers to schemas declared in another library.
@GenerateSchema()
class Review {
  const Review(
    this.reviewer, {
    required this.verdict,
    required this._headline,
    this.stars = _defaultStars,
    this.note,
  });

  factory Review.fromJson(Map<String, Object?> json) => _$ReviewFromJson(json);

  static final ObjectSchema schema = _$ReviewSchema;

  final Author reviewer;

  final Status verdict;

  /// One line, without a full stop.
  @SchemaField(pattern: r'[^.]$')
  final String _headline;

  /// The headline in capitals.
  String get banner => _headline.toUpperCase();

  static const _defaultStars = 3;

  final int stars;

  final Message? note;
}
