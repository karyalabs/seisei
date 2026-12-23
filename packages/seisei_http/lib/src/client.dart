import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_http/src/failure.dart';
import 'package:seisei_http/src/sse.dart';

/// Posts JSON to a model API and reads its reply, whole or as events.
///
/// Every call retries under [retry], stops when its [GenerationAbort] fires,
/// and fails only with a [SeiseiException]:
///
/// - an error status goes through `onFailure`, which a provider writes to
///   read its API's error body;
/// - headers that cannot be made or sent are [SeiseiErrorCode.unauthorized],
///   unless `headers` throws a [SeiseiException] of its own;
/// - a URL that is not `http` or `https` is [SeiseiErrorCode.invalidRequest];
/// - no connection, or one lost halfway, is [SeiseiErrorCode.network];
/// - a body that is not JSON is [SeiseiErrorCode.decodeFailed].
///
/// A reply that has started is never retried.
final class ModelHttpClient {
  /// Creates a client for [service].
  ///
  /// A given [httpClient] stays the caller's to close.
  ModelHttpClient({
    required this.service,
    this.retry,
    http.Client? httpClient,
  }) : _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  /// What the API is called in error messages, such as `the Gemini API`.
  final String service;

  /// Retries before a reply starts, or `null` to fail on the first error.
  final RetryPolicy? retry;

  final http.Client _client;
  final bool _ownsClient;

  /// Posts [body] to [url] and returns the reply's JSON object.
  Future<JsonMap> post(
    Uri url, {
    required JsonMap body,
    required FutureOr<Map<String, String>> Function() headers,
    required GenerationAbort abort,
    required SeiseiException Function(HttpFailure failure) onFailure,
  }) async {
    final response = await _send(
      url,
      body: body,
      accept: 'application/json',
      headers: headers,
      abort: abort,
      onFailure: onFailure,
    );
    final String text;
    try {
      text = await abort.guard(response.stream.bytesToString());
    } on Object catch (error) {
      throw _lost(error, url, abort);
    }
    if (_decode(text) case final JsonMap json) return json;
    throw SeiseiException(
      SeiseiErrorCode.decodeFailed,
      'The reply from $service is not a JSON object.',
      source: text,
    );
  }

  /// Posts [body] to [url] and returns the JSON object in each server-sent
  /// event, up to a `[DONE]` marker. Events that are not objects are skipped.
  ///
  /// [onDone] is called at the marker. A stream that closes without one may
  /// have been cut off; providers whose API has no other sign of a complete
  /// reply check for it.
  Stream<JsonMap> postForEvents(
    Uri url, {
    required JsonMap body,
    required FutureOr<Map<String, String>> Function() headers,
    required GenerationAbort abort,
    required SeiseiException Function(HttpFailure failure) onFailure,
    void Function()? onDone,
  }) async* {
    final response = await _send(
      url,
      body: body,
      accept: 'text/event-stream',
      headers: headers,
      abort: abort,
      onFailure: onFailure,
    );
    final events = StreamIterator(serverSentData(response.stream));
    try {
      while (true) {
        final bool hasNext;
        try {
          // Guarded as well as triggered: not every client can abort.
          hasNext = await abort.guard(events.moveNext());
        } on Object catch (error) {
          throw _lost(error, url, abort);
        }
        if (!hasNext) return;
        if (events.current == '[DONE]') {
          onDone?.call();
          return;
        }
        if (_decode(events.current) case final JsonMap event) yield event;
      }
    } finally {
      // Not awaited: a stalled connection may never confirm the cancel.
      events.cancel().ignore();
    }
  }

  /// Closes the HTTP client if this object created it.
  void close() {
    if (_ownsClient) _client.close();
  }

  Future<http.StreamedResponse> _send(
    Uri url, {
    required JsonMap body,
    required String accept,
    required FutureOr<Map<String, String>> Function() headers,
    required GenerationAbort abort,
    required SeiseiException Function(HttpFailure failure) onFailure,
  }) async {
    if (!(url.isScheme('http') || url.isScheme('https')) || url.host.isEmpty) {
      throw SeiseiException(
        SeiseiErrorCode.invalidRequest,
        'The base URL for $service must start with http:// or https://.',
      );
    }
    final encoded = jsonEncode(body);
    for (var attempt = 1; ; attempt++) {
      abort.throwIfAborted();
      SeiseiException failure;
      var mayRetry = true;
      try {
        // Read again for each attempt: a token may have been refreshed.
        final provided = await _headers(headers, abort);
        final request =
            http.AbortableRequest('POST', url, abortTrigger: abort.trigger)
              ..headers.addAll({
                'content-type': 'application/json',
                'accept': accept,
                ...provided,
              })
              ..body = encoded;
        final response = await abort.guard(_client.send(request));
        final status = response.statusCode;
        if (status >= 200 && status < 300) return response;
        // OpenAI and Anthropic say with this when a retry is no use.
        mayRetry = response.headers['x-should-retry'] != 'false';
        final bytes = await abort.guard(response.stream.toBytes());
        failure = onFailure(
          HttpFailure(
            status,
            body: utf8.decode(bytes, allowMalformed: true),
            headers: response.headers,
          ),
        );
      } on SeiseiException catch (error) {
        if (abort.isAborted) throw abort.exception;
        failure = error;
      } on FormatException {
        // Thrown for a header value that cannot be sent. It quotes the
        // value, which may be a key, so it is not kept as the source.
        throw SeiseiException(
          SeiseiErrorCode.unauthorized,
          'A header for $service has characters HTTP does not allow. Check '
          'the API key for spaces or line breaks.',
        );
      } on Object catch (error) {
        if (abort.isAborted) throw abort.exception;
        failure = SeiseiException(
          SeiseiErrorCode.network,
          'Could not reach $service at ${_address(url)}.',
          source: error,
        );
      }
      final delay = mayRetry ? retry?.delayAfterError(attempt, failure) : null;
      if (delay == null) throw failure;
      await abort.guard(retry!.wait(delay));
    }
  }

  Future<Map<String, String>> _headers(
    FutureOr<Map<String, String>> Function() headers,
    GenerationAbort abort,
  ) async {
    try {
      return await abort.guard(Future.sync(headers));
    } on SeiseiException {
      rethrow;
    } on Object catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.unauthorized,
        'Could not get credentials for $service: $error',
        source: error,
      );
    }
  }

  SeiseiException _lost(Object error, Uri url, GenerationAbort abort) {
    if (abort.isAborted) return abort.exception;
    return SeiseiException(
      SeiseiErrorCode.network,
      'The connection to $service at ${_address(url)} was lost during the '
      'reply.',
      source: error,
    );
  }

  /// [url] without its query, which can hold a key.
  static String _address(Uri url) => '${url.origin}${url.path}';

  Object? _decode(String source) {
    try {
      return jsonDecode(source);
    } on FormatException catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The reply from $service is not valid JSON: ${error.message}',
        source: source,
      );
    }
  }
}
