import 'dart:async';

import 'package:seisei/seisei.dart';
import 'package:seisei_test/seisei_test.dart';
import 'package:test/test.dart';

GenerationRequest<String> _request() {
  return GenerationRequest<String>(
    prompt: 'Hi',
    decode: (raw) => raw! as String,
    privacyPolicy: PrivacyPolicy.cloudAllowed,
  );
}

const _rateLimited = RateLimitedException(
  'Slow down.',
  retryAfter: Duration(seconds: 2),
);

/// Replies with fixed usage, as a real provider reports it.
final class _MeteredProvider implements SeiseiProvider {
  _MeteredProvider(this.id);

  @override
  final String id;

  @override
  Future<ProviderAvailability> availability() async {
    return const ProviderAvailability.available(
      capabilities: {
        ModelCapability.structuredGeneration,
        ModelCapability.streaming,
      },
    );
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    return GenerationResponse<T>(
      value: request.decode('ok'),
      providerId: id,
      usage: const GenerationUsage(inputTokens: 10, outputTokens: 3),
    );
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    yield GenerationChunk<T>(providerId: id, delta: 'o');
    yield GenerationChunk<T>(
      providerId: id,
      value: request.decode('ok'),
      usage: const GenerationUsage(inputTokens: 4, outputTokens: 1),
      isDone: true,
    );
  }
}

void main() {
  group('RetryPolicy', () {
    test('should back off exponentially, jittered, up to the maximum', () {
      final policy = RetryPolicy(
        maxAttempts: 5,
        initialDelay: const Duration(seconds: 1),
        maxDelay: const Duration(seconds: 3),
        jitter: 0.5,
        random: () => 0.5,
      );

      expect(policy.delayAfter(1), const Duration(milliseconds: 750));
      expect(policy.delayAfter(2), const Duration(milliseconds: 1500));
      expect(policy.delayAfter(3), const Duration(milliseconds: 2250));
      expect(policy.delayAfter(5), isNull);
      expect(
        const RetryPolicy(maxAttempts: 9999, jitter: 0).delayAfter(5000),
        const Duration(seconds: 20),
      );
    });

    test('should use Retry-After and give up when it is too long', () {
      const policy = RetryPolicy(maxDelay: Duration(seconds: 10));

      expect(
        policy.delayAfter(1, retryAfter: const Duration(seconds: 4)),
        const Duration(seconds: 4),
      );
      expect(
        policy.delayAfter(1, retryAfter: const Duration(minutes: 1)),
        isNull,
      );
    });
  });

  group('withRetry', () {
    test('should retry a rate limit after its Retry-After', () async {
      final waits = <Duration>[];
      final inner = ScriptedProvider(
        id: 'a',
        replies: const [
          ScriptedReply.error(_rateLimited),
          ScriptedReply.value('ok'),
        ],
      );
      final provider = inner.withRetry(
        RetryPolicy(sleep: (delay) async => waits.add(delay)),
      );

      final response = await provider.generate(_request());

      expect(response.value, 'ok');
      expect(provider.id, 'a');
      expect(waits, [const Duration(seconds: 2)]);
    });

    test('should not retry failures a second attempt cannot fix', () async {
      for (final code in [
        SeiseiErrorCode.unauthorized,
        SeiseiErrorCode.refused,
        SeiseiErrorCode.decodeFailed,
        SeiseiErrorCode.cancelled,
      ]) {
        final inner = ScriptedProvider(
          id: 'a',
          replies: [
            ScriptedReply.error(SeiseiException(code, 'No.')),
            const ScriptedReply.value('ok'),
          ],
        );
        final provider = inner.withRetry(
          const RetryPolicy(initialDelay: Duration.zero),
        );

        await expectLater(
          provider.generate(_request()),
          throwsA(isA<SeiseiException>().having((e) => e.code, 'code', code)),
        );
        expect(inner.requests, hasLength(1), reason: code.name);
      }
    });

    test('should retry a stream only before its first chunk', () async {
      const down = SeiseiException(
        SeiseiErrorCode.providerUnavailable,
        'Down.',
      );
      final inner = ScriptedProvider(
        id: 'a',
        replies: const [
          ScriptedReply.error(down),
          ScriptedReply.error(down, deltas: ['partial']),
          ScriptedReply.value('ok'),
        ],
      );
      final provider = inner.withRetry(
        const RetryPolicy(initialDelay: Duration.zero),
      );

      final deltas = <String?>[];
      await expectLater(
        provider.stream(_request()).map((chunk) => deltas.add(chunk.delta)),
        emitsThrough(emitsError(same(down))),
      );
      expect(deltas, ['partial']);
      expect(inner.requests, hasLength(2));
    });
  });

  group('observe', () {
    test('should report usage, latency and the serving provider', () async {
      final events = <ProviderEvent>[];
      final provider = SeiseiRouter([
        _MeteredProvider('cloud'),
      ]).observe(events.add);

      await provider.generate(_request());

      expect(events, hasLength(2));
      final started = events.first as ProviderRequestStarted;
      final finished = events.last as ProviderRequestFinished;
      expect(started.providerId, 'router');
      expect(finished.requestId, started.requestId);
      expect(finished.providerId, 'cloud');
      expect(finished.usage?.totalTokens, 13);
      expect(finished.latency, greaterThanOrEqualTo(Duration.zero));
    });

    test('should report a failure with its code', () async {
      final events = <ProviderEvent>[];
      final provider = ScriptedProvider(
        id: 'a',
        replies: const [ScriptedReply.error(_rateLimited)],
      ).observe(events.add);

      await expectLater(provider.generate(_request()), throwsA(_rateLimited));

      final failed = events.last as ProviderRequestFailed;
      expect(failed.error.code, SeiseiErrorCode.rateLimited);
    });
  });

  group('UsageMeter', () {
    test('should add up requests and tokens per provider', () async {
      final meter = UsageMeter();
      final a = _MeteredProvider('a').observe(meter.record);
      final b = ScriptedProvider(
        id: 'b',
        replies: const [ScriptedReply.error(_rateLimited)],
      ).observe(meter.record);

      await a.generate(_request());
      await a.stream(_request()).drain<void>();
      await expectLater(b.generate(_request()), throwsA(_rateLimited));

      expect(meter.snapshot(), {
        'a': const UsageTotals(requests: 2, inputTokens: 14, outputTokens: 4),
        'b': const UsageTotals(requests: 1, failures: 1),
      });
      expect(meter.total.totalTokens, 18);
    });
  });

  test('should stop a stalled stream at the timeout or when the listener '
      'leaves', () async {
    final stalled = _StalledProvider();
    final client = SeiseiClient(
      provider: SeiseiRouter([stalled.withRetry()]),
    );
    await expectLater(
      client
          .stream(
            _request().copyWith(timeout: const Duration(milliseconds: 20)),
          )
          .toList(),
      throwsSeiseiError(SeiseiErrorCode.timeout),
    );

    final subscription = client.stream(_request()).listen((_) {});
    await pumpEventQueue();
    await subscription.cancel();
    expect(stalled.last!.cancellation!.isCancelled, isTrue);
  });

  test('should count a stream as finished when the listener stops at the '
      'done chunk', () async {
    final meter = UsageMeter();
    await SeiseiClient(
      provider: _MeteredProvider('a').observe(meter.record),
    ).stream(_request()).firstWhere((chunk) => chunk.isDone);
    await pumpEventQueue();

    expect(meter.total.failures, 0);
    expect(meter.total.outputTokens, 1);
  });

  test('should pass on a provider that throws instead of streaming', () async {
    final client = SeiseiClient(
      provider: _StalledProvider(error: StateError('closed')),
    );

    await expectLater(client.stream(_request()).toList(), throwsStateError);
  });

  test('should give up on an availability check that never ends', () async {
    final provider = _StalledProvider(checksForever: true);
    final request = _request().copyWith(
      timeout: const Duration(milliseconds: 20),
    );

    for (final wrapped in [
      SeiseiRouter([provider]),
      provider.withEmulatedTools(),
    ]) {
      await expectLater(
        wrapped.generate(request),
        throwsSeiseiError(SeiseiErrorCode.timeout),
      );
    }
  });
}

/// Never answers and ignores the request's timeout and cancellation.
final class _StalledProvider implements SeiseiProvider {
  _StalledProvider({this.error, this.checksForever = false});

  /// Whether the availability check never ends either.
  final bool checksForever;

  /// Thrown by [stream] right away, when set.
  final Error? error;
  GenerationRequest<Object?>? last;

  @override
  String get id => 'stalled';

  @override
  Future<ProviderAvailability> availability() async {
    if (checksForever) await Completer<void>().future;
    return const ProviderAvailability.available(
      capabilities: {ModelCapability.streaming},
    );
  }

  @override
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request) =>
      Completer<GenerationResponse<T>>().future;

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) {
    if (error case final error?) throw error;
    last = request;
    return _never<T>();
  }

  Stream<GenerationChunk<T>> _never<T>() async* {
    await Completer<void>().future;
  }
}
