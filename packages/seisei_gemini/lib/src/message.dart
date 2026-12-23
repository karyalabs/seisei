import 'package:seisei/seisei.dart';

/// Model output from one Gemini `generateContent` call.
///
/// `GeminiProvider` puts this in [GenerationResponse.rawValue] and in the
/// terminal [GenerationChunk.rawValue] of a stream, so apps can read the
/// finish reason, usage and raw parts alongside the decoded value.
final class GeminiMessage {
  /// Creates a message.
  const GeminiMessage({
    this.text,
    this.toolCalls = const [],
    this.parts = const [],
    this.finishReason,
    this.blockReason,
    this.model,
    this.usage = const {},
    this.raw,
  });

  /// Text of the reply's `text` parts, joined, or null when there were
  /// none, for example when the model only called functions. Thought
  /// summaries (`thought: true` parts) are left out.
  final String? text;

  /// Tool calls from the reply's `functionCall` parts, in order.
  final List<ToolCall> toolCalls;

  /// The candidate's parts as the API returned them, thought signatures
  /// included. For a stream they are assembled from the events, with
  /// adjacent text parts joined unless one is signed.
  final List<Map<String, Object?>> parts;

  /// The candidate's finish reason, such as `STOP`, `MAX_TOKENS` or
  /// `SAFETY`.
  final String? finishReason;

  /// `promptFeedback.blockReason`, set when the prompt itself was blocked
  /// and no candidate was returned.
  final String? blockReason;

  /// Model version reported by the API (`modelVersion`).
  final String? model;

  /// The `usageMetadata` reported by the API, when present.
  final Map<String, Object?> usage;

  /// Raw response body for a non-streamed message.
  ///
  /// Streamed messages are assembled from many events, so this is null.
  final Object? raw;
}
