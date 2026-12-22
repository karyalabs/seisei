import 'dart:async';

import 'package:seisei/seisei.dart';
import 'package:seisei_android/seisei_android.dart';
import 'package:test/test.dart';

const _schema = ObjectSchema(
  name: 'Task',
  required: {
    'title': StringSchema(),
    'priority': IntegerSchema(minimum: 1, maximum: 3),
  },
);

Matcher _throwsCode(SeiseiErrorCode code) => throwsA(
  isA<SeiseiException>().having((error) => error.code, 'code', code),
);

GenerationRequest<Map<String, Object?>> _structured() {
  return GenerationRequest<Map<String, Object?>>.structured(
    prompt: 'Make a task.',
    schema: _schema,
    fromJson: (json) => json,
  );
}

void main() {
  group('availability', () {
    test('should report on-device capabilities when available', () async {
      final provider = GeminiNanoProvider(backend: _FakeBackend());

      final availability = await provider.availability();

      expect(availability.isAvailable, isTrue);
      expect(
        availability.capabilities,
        containsAll([
          ModelCapability.onDeviceInference,
          ModelCapability.streaming,
          ModelCapability.structuredGeneration,
        ]),
      );
      expect(
        availability.capabilities,
        isNot(contains(ModelCapability.toolCalling)),
      );
    });

    test('should map each platform status to a stable reason', () async {
      final expected = {
        GeminiNanoStatus.downloadable: 'gemini_nano_not_downloaded',
        GeminiNanoStatus.downloading: 'gemini_nano_downloading',
        GeminiNanoStatus.unavailable: 'gemini_nano_unsupported_device',
        GeminiNanoStatus.unsupportedOs: 'android_unsupported_os',
        GeminiNanoStatus.notReady: 'aicore_not_ready',
      };
      for (final MapEntry(key: status, value: reason) in expected.entries) {
        final provider = GeminiNanoProvider(
          backend: _FakeBackend(currentStatus: status),
        );

        final availability = await provider.availability();

        expect(availability.isAvailable, isFalse, reason: '$status');
        expect(availability.reason, reason);
      }
    });

    test('should fail generation with providerUnavailable', () async {
      final backend = _FakeBackend(
        currentStatus: GeminiNanoStatus.downloadable,
      );
      final provider = GeminiNanoProvider(backend: backend);

      await expectLater(
        provider.generate(
          GenerationRequest<String>(prompt: 'Hi', decode: (raw) => '$raw'),
        ),
        throwsA(
          isA<SeiseiException>().having(
            (error) => error.code,
            'code',
            SeiseiErrorCode.providerUnavailable,
          ),
        ),
      );
      expect(backend.prompts, isEmpty);
    });
  });

  group('structured output', () {
    test('should put the schema in the prompt and decode the reply', () async {
      final backend = _FakeBackend(
        replies: ['```json\n{"title": "Ship", "priority": 2}\n```'],
      );
      final provider = GeminiNanoProvider(backend: backend);

      final response = await provider.generate(_structured());

      expect(response.value, {'title': 'Ship', 'priority': 2});
      expect(backend.prompts.single, contains('"priority"'));
      expect(backend.prompts.single, endsWith('Make a task.'));
    });

    test('should retry once with the validation errors', () async {
      final backend = _FakeBackend(
        replies: [
          '{"title": "Ship", "priority": 9}',
          '{"title": "Ship", "priority": 3}',
        ],
      );
      final provider = GeminiNanoProvider(backend: backend);

      final response = await provider.generate(_structured());

      expect(response.value, {'title': 'Ship', 'priority': 3});
      expect(backend.prompts.last, contains('"priority": 9'));
    });

    test('should fail with decodeFailed after a second bad reply', () async {
      final backend = _FakeBackend(replies: ['not json', '{"title": 1}']);
      final provider = GeminiNanoProvider(backend: backend);

      await expectLater(
        provider.generate(_structured()),
        _throwsCode(SeiseiErrorCode.decodeFailed),
      );
    });

    test('should report a cut-off reply without a retry', () async {
      final backend = _FakeBackend(
        replies: ['{"title": "Sh'],
        deltas: ['{"title": "Sh'],
        finishReason: FinishReason.length,
      );
      final provider = GeminiNanoProvider(backend: backend);

      await expectLater(
        provider.generate(_structured()),
        _throwsCode(SeiseiErrorCode.truncated),
      );
      await expectLater(
        provider.stream(_structured()).drain<void>(),
        _throwsCode(SeiseiErrorCode.truncated),
      );
      expect(backend.prompts, hasLength(2));
    });
  });

  group('stream', () {
    test('should emit deltas then the validated value', () async {
      final backend = _FakeBackend(
        deltas: ['{"title": ', '"Ship", ', '"priority": 1}'],
      );
      final provider = GeminiNanoProvider(backend: backend);

      final chunks = await provider.stream(_structured()).toList();

      expect(chunks.where((chunk) => !chunk.isDone).map((c) => c.delta), [
        '{"title": ',
        '"Ship", ',
        '"priority": 1}',
      ]);
      expect(chunks.last.isDone, isTrue);
      expect(chunks.last.value, {'title': 'Ship', 'priority': 1});
    });

    test('should stream partial values past a code fence', () async {
      final provider = GeminiNanoProvider(
        backend: _FakeBackend(
          deltas: ['```json\n{"title": "Sh', 'ip", "priority": 1}\n```'],
        ),
      );

      final chunks = await provider.stream(_structured()).toList();

      expect(chunks.first.partialValue, {'title': 'Sh'});
      expect(chunks[1].partialValue, {'title': 'Ship', 'priority': 1});
      expect(chunks.last.value, {'title': 'Ship', 'priority': 1});
    });

    test('should map native error codes', () async {
      for (final (native, code) in [
        ('BUSY', SeiseiErrorCode.rateLimited),
        ('REQUEST_TOO_LARGE', SeiseiErrorCode.contextLengthExceeded),
        ('REQUEST_TOO_SMALL', SeiseiErrorCode.invalidRequest),
        ('REQUEST_PROCESSING_ERROR', SeiseiErrorCode.refused),
        ('RESPONSE_PROCESSING_ERROR', SeiseiErrorCode.refused),
        ('RESPONSE_GENERATION_ERROR', SeiseiErrorCode.refused),
        ('NOT_ENOUGH_DISK_SPACE', SeiseiErrorCode.providerUnavailable),
      ]) {
        final provider = GeminiNanoProvider(
          backend: _FakeBackend(
            streamError: GeminiNanoException(native, 'Try later.'),
          ),
        );
        await expectLater(
          provider.stream(GenerationRequest.text('Hi')).drain<void>(),
          throwsA(
            isA<SeiseiException>()
                .having((error) => error.code, 'code', code)
                .having((error) => error.message, 'message', contains(native)),
          ),
        );
      }
    });
  });
}

final class _FakeBackend implements GeminiNanoBackend {
  _FakeBackend({
    this.currentStatus = GeminiNanoStatus.available,
    List<String> replies = const [],
    this.deltas = const [],
    this.streamError,
    this.finishReason = FinishReason.stop,
  }) : _replies = [...replies];

  final GeminiNanoStatus currentStatus;
  final List<String> _replies;
  final List<String> deltas;
  final GeminiNanoException? streamError;
  final FinishReason finishReason;
  final prompts = <String>[];

  @override
  Future<GeminiNanoStatus> status(GeminiNanoConfig config) async =>
      currentStatus;

  @override
  Stream<GeminiNanoDownloadEvent> download(GeminiNanoConfig config) =>
      const Stream.empty();

  @override
  Future<void> warmup(GeminiNanoConfig config) async {}

  @override
  Future<GeminiNanoReply> generate(GeminiNanoRequest request) async {
    prompts.add(request.prompt);
    return GeminiNanoReply(_replies.removeAt(0), finishReason: finishReason);
  }

  @override
  Stream<GeminiNanoReply> stream(GeminiNanoRequest request) async* {
    prompts.add(request.prompt);
    if (streamError case final error?) throw error;
    yield* Stream.fromIterable(deltas.map(GeminiNanoReply.new));
    yield GeminiNanoReply('', finishReason: finishReason);
  }
}
