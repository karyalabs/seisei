import 'dart:convert';

import 'package:http_parser/http_parser.dart' as http_parser;
import 'package:seisei/seisei.dart';

/// A model API's reply with an error status.
///
/// [code] maps the status the same way for every provider. A provider reads
/// a more precise reason from [error] and passes it to [toException].
final class HttpFailure {
  /// Describes a reply with an error [status].
  const HttpFailure(this.status, {this.body = '', this.headers = const {}});

  /// HTTP status code.
  final int status;

  /// Response body.
  final String body;

  /// Response headers, with lowercase names as in `package:http`.
  final Map<String, String> headers;

  /// The `error` object of a JSON [body], which is where OpenAI, Anthropic
  /// and Google put the reason. An `error` or `detail` that is only text
  /// becomes its `message`. Empty when there is none.
  JsonMap get error {
    try {
      final decoded = jsonDecode(body);
      return switch (decoded is List ? decoded.firstOrNull : decoded) {
        {'error': final JsonMap error} => error,
        {'error': final String message} ||
        {'detail': final String message} => {'message': message},
        _ => const {},
      };
    } on FormatException {
      return const {};
    }
  }

  /// The error code for [status].
  SeiseiErrorCode get code => switch (status) {
    401 || 402 || 403 => SeiseiErrorCode.unauthorized,
    408 || 504 => SeiseiErrorCode.timeout,
    429 => SeiseiErrorCode.rateLimited,
    // A redirect is not followed for a POST, so a 3xx means a wrong URL.
    >= 300 && < 500 => SeiseiErrorCode.invalidRequest,
    _ => SeiseiErrorCode.providerUnavailable,
  };

  /// The wait the `Retry-After` header asks for, in seconds or as an HTTP
  /// date. `null` when it is absent or malformed.
  Duration? get retryAfter {
    final value = headers['retry-after'];
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) return Duration(seconds: seconds);
    try {
      final wait = http_parser.parseHttpDate(value).difference(DateTime.now());
      return wait.isNegative ? Duration.zero : wait;
    } on FormatException {
      return null;
    }
  }

  /// The failure as a [SeiseiException] with [message].
  ///
  /// [code] and [retryAfter] override what the status and headers say. A
  /// rate limit becomes a [RateLimitedException], with [isQuota] when an
  /// allowance is used up.
  SeiseiException toException(
    String message, {
    SeiseiErrorCode? code,
    Duration? retryAfter,
    bool isQuota = false,
    Object? source,
  }) {
    final resolved = code ?? this.code;
    if (resolved == SeiseiErrorCode.rateLimited) {
      return RateLimitedException(
        message,
        retryAfter: retryAfter ?? this.retryAfter,
        isQuota: isQuota,
        source: source ?? body,
      );
    }
    return SeiseiException(
      resolved,
      message,
      retryAfter: retryAfter ?? this.retryAfter,
      source: source ?? body,
    );
  }
}
