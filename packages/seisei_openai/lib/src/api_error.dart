import 'package:seisei/seisei.dart';
import 'package:seisei_http/seisei_http.dart';

/// An error the OpenAI API reported, found as the `source` of the
/// [SeiseiException] a request fails with.
final class OpenAiApiError {
  /// Creates an error.
  const OpenAiApiError({
    required this.message,
    this.code,
    this.status,
    this.raw,
  });

  /// OpenAI's error code, such as `context_length_exceeded`.
  final String? code;

  /// OpenAI's message.
  final String message;

  /// The HTTP status, when the error came with one.
  final int? status;

  /// The body or event that carried the error.
  final Object? raw;

  @override
  String toString() => 'OpenAiApiError(${code ?? status}: $message)';
}

/// Error code OpenAI sends when the share of a ChatGPT plan that the user
/// gave this app is used up.
const planUsageLimitErrorCode = 'subscription_sharing_usage_limit_exceeded';

/// Maps an OpenAI-style [error] object to a [SeiseiException] whose source
/// is an [OpenAiApiError].
///
/// [failure] is the HTTP reply it came with; leave it out for an error
/// inside a stream or a 200 reply. The error's `code` is more precise than
/// the status, so it is read first.
SeiseiException openAiException(
  JsonMap error, {
  required String service,
  HttpFailure? failure,
  Object? raw,
}) {
  final code = (error['code'] ?? error['type'])?.toString();
  final message = error['message'] as String?;
  final planLimit = code == planUsageLimitErrorCode;
  final status = failure?.status;
  final reported = status == null ? 'failed' : 'returned HTTP $status';
  return (failure ?? const HttpFailure(500)).toException(
    planLimit
        ? 'This app has used the share of your ChatGPT plan you allowed it. '
              'Raise the limit in ChatGPT settings, under Usage.'
        : '$service $reported${message == null ? '.' : ': $message'}',
    code: switch (code) {
      planUsageLimitErrorCode ||
      'insufficient_quota' ||
      'rate_limit_exceeded' => SeiseiErrorCode.rateLimited,
      'invalid_api_key' || 'token_expired' => SeiseiErrorCode.unauthorized,
      'context_length_exceeded' => SeiseiErrorCode.contextLengthExceeded,
      _ => null,
    },
    isQuota: planLimit || code == 'insufficient_quota',
    source: OpenAiApiError(
      code: code,
      message: message ?? '$service $reported.',
      status: status,
      raw: raw ?? failure?.body,
    ),
  );
}
