import 'package:seisei_apple/src/apple_foundation_models_provider.dart';
import 'package:seisei_apple/src/foundation_models_schema.dart';

/// Backend abstraction for Apple Foundation Models.
abstract interface class AppleFoundationModelsBackend {
  /// Returns availability of the system model.
  Future<AppleFoundationModelsAvailability> availability();

  /// Generates a response with the on-device model.
  Future<Object?> respond(AppleFoundationModelsRequest request);

  /// Streams response chunks from the on-device model: text deltas, or
  /// snapshots of a structured reply. The last event is an
  /// [AppleFoundationModelsDone] with the whole reply.
  Stream<Object?> stream(AppleFoundationModelsRequest request);

  /// Drops the native session named [sessionId], kept for requests that set
  /// [AppleFoundationModelsRequest.sessionId]. Backends without sessions do
  /// nothing.
  Future<void> closeSession(String sessionId);
}

/// The event that ends an [AppleFoundationModelsBackend.stream], with the
/// whole reply.
final class AppleFoundationModelsDone {
  /// Creates the final event for the finished reply [value].
  const AppleFoundationModelsDone(this.value);

  /// The whole reply: its text, or JSON for a structured request.
  final Object? value;
}

/// Backend request.
final class AppleFoundationModelsRequest {
  /// Creates a backend request.
  const AppleFoundationModelsRequest({
    required this.prompt,
    this.schema,
    this.instructions,
    this.temperature,
    this.maximumResponseTokens,
    this.stream = false,
    this.abortTrigger,
    this.sessionId,
  });

  /// Prompt text.
  final String prompt;

  /// FoundationModels generation schema for a structured reply, as written
  /// by [FoundationModelsSchemaEncoder.encodeObject].
  final Map<String, Object?>? schema;

  /// Whether the reply is structured, from [schema].
  bool get isStructured => schema != null;

  /// System instructions for the session.
  final String? instructions;

  /// Sampling temperature.
  final double? temperature;

  /// Most tokens the model may generate.
  final int? maximumResponseTokens;

  /// Whether streaming is requested.
  final bool stream;

  /// Completes when the caller gives up on the request, after a timeout or
  /// a cancellation. Backends should stop native work when it completes.
  final Future<void>? abortTrigger;

  /// Names a native session kept between requests, so the model sees the
  /// earlier turns. Null runs the request in a fresh session. Set by
  /// [AppleFoundationModelsSession].
  final String? sessionId;
}

/// Availability of Apple Foundation Models.
final class AppleFoundationModelsAvailability {
  /// Creates an availability result.
  const AppleFoundationModelsAvailability({
    required this.systemAvailable,
    this.reason,
  });

  /// Whether the local system model is available.
  final bool systemAvailable;

  /// Optional diagnostic reason.
  final String? reason;
}

/// A failure the native bridge reported, with the code the plugin derived
/// from the FoundationModels error.
///
/// Backends that talk to the native plugin, such as the method-channel
/// backend in `seisei_apple_flutter`, throw this so that
/// [AppleFoundationModelsProvider] can map the failure onto a
/// `SeiseiException` without depending on Flutter.
final class AppleFoundationModelsBackendException implements Exception {
  /// Creates a backend exception with the native [code] and [message].
  const AppleFoundationModelsBackendException({
    required this.code,
    this.message,
    this.details,
  });

  /// Error code from the native plugin, for example `rate_limited`.
  final String code;

  /// Human-readable message from the native plugin.
  final String? message;

  /// Extra native diagnostics, if any.
  final Object? details;

  @override
  String toString() =>
      'AppleFoundationModelsBackendException($code, ${message ?? ''})';
}
