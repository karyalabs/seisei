import 'package:seisei/src/capability.dart';
import 'package:seisei/src/retry.dart';

/// Stable error codes suitable for tests and diagnostics.
enum SeiseiErrorCode {
  /// The provider does not support a capability the request requires.
  unsupportedCapability,

  /// The provider cannot serve requests now: its model is missing or still
  /// downloading, or its service is failing.
  providerUnavailable,

  /// The provider's service could not be reached. The device may be
  /// offline, or a local server may not be running.
  network,

  /// The provider rejected the request itself, for example for an unknown
  /// model name or an option it does not accept. Sending it again fails the
  /// same way.
  invalidRequest,

  /// The messages, instructions and tools are longer than the model can
  /// read at once. Send less, or use a model with a larger context.
  contextLengthExceeded,

  /// The privacy policy rejected every candidate provider.
  privacyPolicyRejected,

  /// The model output did not match the request's schema or could not be
  /// decoded into the requested type.
  decodeFailed,

  /// A run reached its step limit while the model was still calling tools.
  toolStepLimitExceeded,

  /// The credentials were missing, wrong or not allowed to use the model.
  /// Ask the user to sign in again; retrying does not help.
  unauthorized,

  /// The provider is rate limiting this app. See
  /// [SeiseiException.retryAfter] and [RateLimitedException.isQuota].
  rateLimited,

  /// The request took longer than `GenerationRequest.timeout`, or the
  /// provider timed out.
  timeout,

  /// The model or its safety system refused to answer.
  refused,

  /// The reply was cut off, usually at the output token limit, and could not
  /// be decoded.
  truncated,

  /// The request was cancelled through its `CancellationToken`.
  cancelled,

  /// A failure the provider did not explain, such as a bug in a provider.
  /// See [SeiseiException.source].
  unknown,
}

/// Base exception for Seisei failures.
base class SeiseiException implements Exception {
  /// Creates a Seisei exception.
  const SeiseiException(
    this.code,
    this.message, {
    this.source,
    this.retryAfter,
  });

  /// Stable error code.
  final SeiseiErrorCode code;

  /// Human-readable message.
  final String message;

  /// Raw failing value or underlying error.
  final Object? source;

  /// How long the provider asked the app to wait, when it said.
  final Duration? retryAfter;

  /// Whether the same request may succeed later without a change: a rate
  /// limit, a timeout, no connection or an unavailable provider.
  ///
  /// `RetryPolicy` retries these by default. An app can use it to decide
  /// between a "Try again" button and asking the user to change something.
  bool get isRetryable => RetryPolicy.defaultRetryOn.contains(code);

  @override
  String toString() => 'SeiseiException($code): $message';
}

/// Thrown when capabilities are not supported.
final class UnsupportedCapabilityException extends SeiseiException {
  /// Creates an unsupported capability exception.
  UnsupportedCapabilityException({
    required this.providerId,
    required this.unsupportedCapabilities,
  }) : super(
         SeiseiErrorCode.unsupportedCapability,
         _explain(providerId, unsupportedCapabilities),
       );

  static String _explain(String providerId, Set<ModelCapability> missing) {
    final names = [for (final capability in missing) capability.id].join(', ');
    final hint =
        missing.contains(ModelCapability.toolCalling) ||
            missing.contains(ModelCapability.multiTurn)
        ? ' withEmulatedTools() adds tools and conversations to a provider '
              'with structured output.'
        : '';
    return '"$providerId" does not support $names.$hint';
  }

  /// Provider that rejected the request.
  final String providerId;

  /// Capabilities the provider cannot satisfy.
  final Set<ModelCapability> unsupportedCapabilities;
}

/// Thrown when a privacy policy prevents routing or generation.
final class PrivacyPolicyRejectedException extends SeiseiException {
  /// Creates a privacy rejection.
  ///
  /// [message] overrides the default explanation, for example to say why a
  /// router refused to fall back to a cloud provider.
  PrivacyPolicyRejectedException(
    this.policy,
    this.providerId, {
    String? message,
  }) : super(
         SeiseiErrorCode.privacyPolicyRejected,
         message ?? _explain(policy, providerId),
       );

  static String _explain(PrivacyPolicy policy, String providerId) {
    return switch (policy) {
      PrivacyPolicy.onDeviceOnly =>
        'The request must stay on device and "$providerId" runs in the cloud.',
      _ =>
        '"$providerId" runs in the cloud and the request does not allow '
            'that. Set privacyPolicy: PrivacyPolicy.cloudAllowed, or put the '
            'provider behind a SeiseiRouter with allowCloudFallback: true.',
    };
  }

  /// Rejected policy.
  final PrivacyPolicy policy;

  /// Provider that could not satisfy the policy.
  final String providerId;
}

/// Thrown when a provider rate limits the app.
final class RateLimitedException extends SeiseiException {
  /// Creates a rate limit failure.
  const RateLimitedException(
    String message, {
    this.isQuota = false,
    super.source,
    super.retryAfter,
  }) : super(SeiseiErrorCode.rateLimited, message);

  /// Whether an allowance is used up, such as a plan's share, a daily quota
  /// or prepaid credit, rather than requests coming too fast.
  ///
  /// Retrying a moment later does not help, so `RetryPolicy` never does.
  /// Tell the user, or let a `SeiseiRouter` use another provider.
  final bool isQuota;

  @override
  bool get isRetryable => !isQuota && super.isRetryable;
}
