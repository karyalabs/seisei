import 'dart:async';

import 'package:meta/meta.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';
import 'package:seisei/src/retry.dart';

/// Something that happened to one request through an [ObservedProvider].
///
/// Every request gets a [ProviderRequestStarted], then exactly one
/// [ProviderRequestFinished] or [ProviderRequestFailed] with the same
/// [requestId].
sealed class ProviderEvent {
  const ProviderEvent({
    required this.requestId,
    required this.providerId,
    required this.streaming,
  });

  /// Numbers the requests of one [ObservedProvider], from 1, so a start can
  /// be matched with its end.
  final int requestId;

  /// The provider that served the request.
  ///
  /// For [ProviderRequestStarted] and [ProviderRequestFailed] this is the
  /// observed provider's id. For [ProviderRequestFinished] it is the
  /// response's `providerId`, so through a `SeiseiRouter` it names the
  /// provider the request ran on.
  final String providerId;

  /// Whether the request came through `stream` rather than `generate`.
  final bool streaming;
}

/// A request was sent to the observed provider.
final class ProviderRequestStarted extends ProviderEvent {
  /// Creates a start event.
  const ProviderRequestStarted({
    required super.requestId,
    required super.providerId,
    required super.streaming,
    required this.request,
  });

  /// The request as sent. Its type argument is erased to `Object?`.
  final GenerationRequest<Object?> request;

  @override
  String toString() => 'ProviderRequestStarted(#$requestId $providerId)';
}

/// A request finished with a response or a completed stream.
final class ProviderRequestFinished extends ProviderEvent {
  /// Creates a finish event.
  const ProviderRequestFinished({
    required super.requestId,
    required super.providerId,
    required super.streaming,
    required this.latency,
    this.usage,
    this.finishReason,
  });

  /// Time from the start to the response, or to the stream's end.
  final Duration latency;

  /// Token usage, when the provider reported it. For a stream, the last
  /// usage a chunk carried.
  final GenerationUsage? usage;

  /// Why the model stopped, when the provider said.
  final FinishReason? finishReason;

  @override
  String toString() =>
      'ProviderRequestFinished(#$requestId $providerId, '
      '${latency.inMilliseconds} ms, ${finishReason?.name}, $usage)';
}

/// A request failed, or a listener cancelled its stream.
final class ProviderRequestFailed extends ProviderEvent {
  /// Creates a failure event.
  const ProviderRequestFailed({
    required super.requestId,
    required super.providerId,
    required super.streaming,
    required this.latency,
    required this.error,
  });

  /// Time from the start to the failure.
  final Duration latency;

  /// What went wrong. A listener that cancels a stream shows up as
  /// [SeiseiErrorCode.cancelled].
  final SeiseiException error;

  @override
  String toString() =>
      'ProviderRequestFailed(#$requestId $providerId, '
      '${latency.inMilliseconds} ms, $error)';
}

/// Receives each [ProviderEvent] of an [ObservedProvider].
///
/// It runs synchronously on the request's path, so keep it short. An error
/// it throws is reported to the current zone and does not fail the request.
typedef ProviderEventCallback = void Function(ProviderEvent event);

/// A provider that reports each request of [inner] to [onEvent], for logs,
/// traces and metrics, without changing the request or its result.
///
/// Create one with `provider.observe(onEvent)`. It keeps [inner]'s [id] and
/// availability.
///
/// Errors other than [SeiseiException] are reported as
/// [SeiseiErrorCode.unknown] failures and then rethrown
/// unchanged.
final class ObservedProvider implements SeiseiProvider {
  /// Observes [inner] with [onEvent].
  ObservedProvider(this.inner, this.onEvent);

  /// The provider that serves each request.
  final SeiseiProvider inner;

  /// Receives the events.
  final ProviderEventCallback onEvent;

  var _requests = 0;

  @override
  String get id => inner.id;

  @override
  Future<ProviderAvailability> availability() => inner.availability();

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    final requestId = ++_requests;
    final watch = Stopwatch()..start();
    _emit(
      ProviderRequestStarted(
        requestId: requestId,
        providerId: id,
        streaming: false,
        request: request,
      ),
    );
    try {
      final response = await inner.generate(request);
      _emit(
        ProviderRequestFinished(
          requestId: requestId,
          providerId: response.providerId,
          streaming: false,
          latency: watch.elapsed,
          usage: response.usage,
          finishReason: response.finishReason,
        ),
      );
      return response;
    } on Object catch (error) {
      _emit(_failed(requestId, false, watch, error));
      rethrow;
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    final requestId = ++_requests;
    final watch = Stopwatch()..start();
    _emit(
      ProviderRequestStarted(
        requestId: requestId,
        providerId: id,
        streaming: true,
        request: request,
      ),
    );
    var providerId = id;
    GenerationUsage? usage;
    FinishReason? finishReason;
    var isDone = false;
    var failed = false;
    try {
      await for (final chunk in inner.stream(request)) {
        providerId = chunk.providerId;
        usage = chunk.usage ?? usage;
        finishReason = chunk.finishReason ?? finishReason;
        isDone = isDone || chunk.isDone;
        yield chunk;
      }
      isDone = true;
    } on Object catch (error) {
      failed = true;
      _emit(_failed(requestId, true, watch, error));
      rethrow;
    } finally {
      // A listener may stop at the done chunk; that request still finished.
      if (!failed && isDone) {
        _emit(
          ProviderRequestFinished(
            requestId: requestId,
            providerId: providerId,
            streaming: true,
            latency: watch.elapsed,
            usage: usage,
            finishReason: finishReason,
          ),
        );
      } else if (!failed) {
        _emit(
          _failed(
            requestId,
            true,
            watch,
            const SeiseiException(
              SeiseiErrorCode.cancelled,
              'The listener cancelled the stream.',
            ),
          ),
        );
      }
    }
  }

  ProviderRequestFailed _failed(
    int requestId,
    bool streaming,
    Stopwatch watch,
    Object error,
  ) {
    return ProviderRequestFailed(
      requestId: requestId,
      providerId: id,
      streaming: streaming,
      latency: watch.elapsed,
      error: error is SeiseiException
          ? error
          : SeiseiException(
              SeiseiErrorCode.unknown,
              'The provider failed: $error',
              source: error,
            ),
    );
  }

  void _emit(ProviderEvent event) {
    try {
      onEvent(event);
    } on Object catch (error, stackTrace) {
      Zone.current.handleUncaughtError(error, stackTrace);
    }
  }
}

/// Token totals for one provider, as read from a [UsageMeter].
@immutable
final class UsageTotals {
  /// Creates totals.
  const UsageTotals({
    this.requests = 0,
    this.failures = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
  });

  /// Requests that finished, failed ones included.
  final int requests;

  /// Requests that failed, cancelled streams included.
  final int failures;

  /// Input tokens the provider reported. Requests without usage add none.
  final int inputTokens;

  /// Output tokens the provider reported.
  final int outputTokens;

  /// [inputTokens] plus [outputTokens].
  int get totalTokens => inputTokens + outputTokens;

  /// These totals plus [other].
  UsageTotals operator +(UsageTotals other) {
    return UsageTotals(
      requests: requests + other.requests,
      failures: failures + other.failures,
      inputTokens: inputTokens + other.inputTokens,
      outputTokens: outputTokens + other.outputTokens,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is UsageTotals &&
        other.requests == requests &&
        other.failures == failures &&
        other.inputTokens == inputTokens &&
        other.outputTokens == outputTokens;
  }

  @override
  int get hashCode =>
      Object.hash(requests, failures, inputTokens, outputTokens);

  @override
  String toString() {
    return 'UsageTotals(requests: $requests, failures: $failures, '
        'input: $inputTokens, output: $outputTokens)';
  }
}

/// Adds up requests and token usage per provider id.
///
/// Feed it from an observer: `provider.observe(meter.record)`. Pricing is
/// left to the app.
final class UsageMeter {
  final _totals = <String, UsageTotals>{};

  /// Adds a finished or failed request. Start events are ignored.
  void record(ProviderEvent event) {
    final UsageTotals add;
    switch (event) {
      case ProviderRequestStarted():
        return;
      case ProviderRequestFinished(:final usage):
        add = UsageTotals(
          requests: 1,
          inputTokens: usage?.inputTokens ?? 0,
          outputTokens: usage?.outputTokens ?? 0,
        );
      case ProviderRequestFailed():
        add = const UsageTotals(requests: 1, failures: 1);
    }
    _totals.update(
      event.providerId,
      (totals) => totals + add,
      ifAbsent: () => add,
    );
  }

  /// Totals so far, by provider id. Later records do not change it.
  Map<String, UsageTotals> snapshot() => Map.unmodifiable(_totals);

  /// Totals over every provider.
  UsageTotals get total {
    return _totals.values.fold(const UsageTotals(), (sum, t) => sum + t);
  }

  /// Forgets every total.
  void reset() => _totals.clear();
}

/// Middleware for any [SeiseiProvider].
///
/// Each returns a provider with the same `id`, so the results compose with
/// each other and with `SeiseiRouter`:
///
/// ```dart
/// final provider = SeiseiRouter([
///   apple.withRetry(const RetryPolicy()),
///   openai,
/// ]).observe(meter.record);
/// ```
extension SeiseiProviderMiddleware on SeiseiProvider {
  /// Retries this provider under [policy]. See [RetryingProvider].
  SeiseiProvider withRetry([RetryPolicy policy = const RetryPolicy()]) {
    return RetryingProvider(this, policy);
  }

  /// Reports each request of this provider to [onEvent]. See
  /// [ObservedProvider].
  SeiseiProvider observe(ProviderEventCallback onEvent) {
    return ObservedProvider(this, onEvent);
  }
}
