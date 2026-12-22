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

/// Codes that mean an allowance is used up, so a retry cannot help.
const Set<String> _quotaCodes = {
  planUsageLimitErrorCode,
  'insufficient_quota',
  'credit_balance_exhausted',
  'organization_spend_limit_exceeded',
  'project_spend_limit_exceeded',
  'api_key_spend_limit_exceeded',
  'organization_usage_limit_exceeded',
};

/// Codes that mean a safety or content policy stopped the request.
const Set<String> _policyCodes = {
  'bio_policy',
  'content_filter',
  'content_policy_violation',
  'cyber_policy',
  'image_content_policy_violation',
  'misalignment_policy_violation',
};

/// Codes with a 403 that signing in again does not fix.
const Set<String> _planRejections = {
  'subscription_sharing_unsupported_capability',
  'subscription_sharing_user_not_eligible',
  'subscription_sharing_route_not_supported',
  'chatpass_v2_scope_not_authorized',
  'chatpass_v2_invalid_authorization_context',
};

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
  final type = error['type']?.toString();
  // Some servers, llama.cpp among them, repeat the HTTP status in `code` and
  // put the reason in `type`.
  final code = switch (error['code']) {
    final num status => type ?? '$status',
    final code => code?.toString() ?? type,
  };
  final message = error['message']?.toString();
  final isQuota = _quotaCodes.contains(code) || type == 'insufficient_quota';
  final planLimit = code == planUsageLimitErrorCode;
  final status = failure?.status;
  final reported = status == null ? 'failed' : 'returned HTTP $status';
  return (failure ?? const HttpFailure(500)).toException(
    planLimit
        ? 'This app has used the share of your ChatGPT plan you allowed it. '
              'Raise the limit in ChatGPT settings, under Usage.'
        : '$service $reported${message == null ? '.' : ': $message'}',
    code: switch (code) {
      _ when isQuota => SeiseiErrorCode.rateLimited,
      'rate_limit_exceeded' ||
      'rate_limit_error' ||
      'slow_down' => SeiseiErrorCode.rateLimited,
      'invalid_api_key' ||
      'token_expired' ||
      'subscription_sharing_invalid_user' => SeiseiErrorCode.unauthorized,
      'context_length_exceeded' ||
      'exceed_context_size_error' => SeiseiErrorCode.contextLengthExceeded,
      _ when _policyCodes.contains(code) => SeiseiErrorCode.refused,
      _ when _planRejections.contains(code) => SeiseiErrorCode.invalidRequest,
      // Without an HTTP status, only the error itself says who is at fault.
      final code?
          when status == null &&
              (code.startsWith('invalid_') ||
                  code.contains('image') ||
                  code == 'data_residency_mismatch' ||
                  type == 'invalid_request_error') =>
        SeiseiErrorCode.invalidRequest,
      _ => null,
    },
    isQuota: isQuota,
    source: OpenAiApiError(
      code: code,
      message: message ?? '$service $reported.',
      status: status,
      raw: raw ?? failure?.body,
    ),
  );
}
