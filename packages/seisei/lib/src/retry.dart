import 'dart:async';
import 'dart:math' as math;

import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';

/// Waits for [delay]. [RetryPolicy.sleep] replaces it in tests.
typedef RetrySleep = Future<void> Function(Duration delay);

/// When to retry a failed request, and how long to wait in between.
///
/// One policy serves every provider: HTTP providers such as
/// `OpenAiCompatibleProvider` and `AnthropicProvider` take it as `retry:`,
/// and any other provider gets it through [RetryingProvider]
/// (`provider.withRetry(policy)`). Both ask [retries] about each failure.
///
/// The wait doubles from [initialDelay] up to [maxDelay], shortened at
/// random by up to [jitter] so that many clients do not retry in step. A
/// `Retry-After` hint from the server takes the place of the backoff, and a
/// hint longer than [maxDelay] ends the retries, since waiting that long is
/// rarely what an interactive app wants.
final class RetryPolicy {
  /// Creates a retry policy.
  ///
  /// [random] returns a number in `[0, 1)` for [jitter]; it defaults to a
  /// shared `Random`. [sleep] waits between attempts; it defaults to
  /// `Future.delayed`. Tests pass `Duration.zero` delays or a fake [sleep].
  const RetryPolicy({
    this.maxAttempts = 3,
    this.initialDelay = const Duration(milliseconds: 500),
    this.maxDelay = const Duration(seconds: 20),
    this.jitter = 0.2,
    this.retryOn = defaultRetryOn,
    this.random,
    this.sleep,
  }) : assert(maxAttempts >= 1, 'maxAttempts must be at least 1'),
       assert(jitter >= 0 && jitter <= 1, 'jitter must be in [0, 1]');

  /// A policy that never retries.
  const RetryPolicy.none() : this(maxAttempts: 1);

  /// Codes that can pass on their own: rate limits, timeouts and
  /// unreachable or failing services.
  ///
  /// Never in the list: [SeiseiErrorCode.cancelled],
  /// [SeiseiErrorCode.refused], [SeiseiErrorCode.unauthorized],
  /// [SeiseiErrorCode.decodeFailed] and the other codes a second attempt
  /// cannot fix.
  static const Set<SeiseiErrorCode> defaultRetryOn = {
    SeiseiErrorCode.rateLimited,
    SeiseiErrorCode.timeout,
    SeiseiErrorCode.network,
    SeiseiErrorCode.providerUnavailable,
  };

  /// Most attempts, the first one included.
  final int maxAttempts;

  /// Wait before the second attempt. It doubles for each later attempt.
  final Duration initialDelay;

  /// Longest wait between attempts.
  final Duration maxDelay;

  /// Share of each backoff, from 0 to 1, that is taken off at random.
  ///
  /// With the default 0.2 a 1 second backoff waits between 0.8 and 1
  /// second. `Retry-After` hints are not shortened.
  final double jitter;

  /// Codes to retry. Defaults to [defaultRetryOn].
  final Set<SeiseiErrorCode> retryOn;

  /// Returns a number in `[0, 1)` for [jitter].
  final double Function()? random;

  /// Waits between attempts.
  final RetrySleep? sleep;

  static final _random = math.Random();

  /// Whether [error] is worth another attempt under [retryOn].
  ///
  /// [SeiseiErrorCode.cancelled] is never retried, even when listed, and
  /// neither is a used-up quota ([RateLimitedException.isQuota]).
  bool retries(SeiseiException error) {
    if (error is RateLimitedException && error.isQuota) return false;
    return error.code != SeiseiErrorCode.cancelled &&
        retryOn.contains(error.code);
  }

  /// The wait before attempt `attempt + 1`, or `null` to stop retrying.
  ///
  /// [retryAfter] is the server's `Retry-After`, when it sent one; it takes
  /// the place of the backoff.
  Duration? delayAfter(int attempt, {Duration? retryAfter}) {
    if (attempt >= maxAttempts) return null;
    if (retryAfter != null) {
      return retryAfter > maxDelay ? null : retryAfter;
    }
    // Compared as doubles, since the doubling overflows a Duration.
    final backoff = initialDelay.inMicroseconds * math.pow(2.0, attempt - 1);
    final capped = initialDelay == Duration.zero
        ? Duration.zero
        : backoff < maxDelay.inMicroseconds
        ? Duration(microseconds: backoff.round())
        : maxDelay;
    if (jitter == 0 || capped == Duration.zero) return capped;
    final draw = (random ?? _random.nextDouble)();
    return capped * (1 - jitter * draw);
  }

  /// The wait before attempt `attempt + 1` after [error], or `null` to stop.
  ///
  /// Reads `Retry-After` from a [RateLimitedException].
  Duration? delayAfterError(int attempt, SeiseiException error) {
    if (!retries(error)) return null;
    final retryAfter = error is RateLimitedException ? error.retryAfter : null;
    return delayAfter(attempt, retryAfter: retryAfter);
  }

  /// Waits for [delay] through [sleep].
  Future<void> wait(Duration delay) {
    return (sleep ?? _delayed)(delay);
  }

  static Future<void> _delayed(Duration delay) => Future<void>.delayed(delay);
}

/// A provider that retries [inner] under [policy].
///
/// Create one with `provider.withRetry(policy)`. It keeps [inner]'s [id] and
/// availability, so routers and meters see the provider it wraps.
///
/// A failure is retried when [RetryPolicy.retries] accepts its code. The
/// request's `timeout` and `cancellation` cover every attempt and wait: once
/// either fires, the request fails with it and is not retried.
///
/// [stream] retries only until the first chunk is emitted, like
/// `SeiseiRouter`, so no output is repeated. A failure after that is passed
/// on to the listener.
///
/// Wrap a provider that has no retry of its own. Wrapping one that was given
/// a `retry:` policy as well multiplies the attempts.
final class RetryingProvider implements SeiseiProvider {
  /// Wraps [inner] with [policy].
  const RetryingProvider(this.inner, this.policy);

  /// The provider that serves each attempt.
  final SeiseiProvider inner;

  /// When to retry and how long to wait.
  final RetryPolicy policy;

  @override
  String get id => inner.id;

  @override
  Future<ProviderAvailability> availability() => inner.availability();

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      for (var attempt = 1; ; attempt++) {
        abort.throwIfAborted();
        try {
          return await abort.guard(inner.generate(request));
        } on SeiseiException catch (error) {
          if (abort.isAborted) throw abort.exception;
          final delay = policy.delayAfterError(attempt, error);
          if (delay == null) rethrow;
          await abort.guard(policy.wait(delay));
        }
      }
    } finally {
      abort.close();
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      for (var attempt = 1; ; attempt++) {
        abort.throwIfAborted();
        final StreamIterator<GenerationChunk<T>> chunks;
        final bool hasFirst;
        StreamIterator<GenerationChunk<T>>? started;
        try {
          started = chunks = StreamIterator(inner.stream(request));
          hasFirst = await abort.guard(chunks.moveNext());
        } on SeiseiException catch (error) {
          started?.cancel().ignore();
          if (abort.isAborted) throw abort.exception;
          final delay = policy.delayAfterError(attempt, error);
          if (delay == null) rethrow;
          await abort.guard(policy.wait(delay));
          continue;
        }
        try {
          if (!hasFirst) return;
          yield chunks.current;
          while (await abort.guard(chunks.moveNext())) {
            yield chunks.current;
          }
        } finally {
          // Not awaited: a stalled provider may never finish.
          chunks.cancel().ignore();
        }
        return;
      }
    } finally {
      abort.close();
    }
  }
}
