import 'dart:async';
import 'dart:io';

import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_apple/src/backend.dart';
import 'package:seisei_apple/src/foundation_models_schema.dart';

/// Seisei provider backed by Apple Foundation Models.
///
/// The provider maps a request's [GenerationRequest.schema],
/// [GenerationRequest.instructions], system messages, temperature and output
/// limit to the Foundation Models session. It serves single-turn requests
/// only: a conversation with earlier replies or tool results, stop
/// sequences, a seed or tools need capabilities it does not report, so a
/// router skips it and a direct call fails with
/// [SeiseiErrorCode.unsupportedCapability]. For a multi-turn conversation,
/// [openSession] keeps the native transcript between requests.
final class AppleFoundationModelsProvider implements SeiseiProvider {
  /// Creates an Apple provider.
  const AppleFoundationModelsProvider({
    required this.backend,
    this.id = 'apple_foundation_models',
  });

  /// Backend used by this provider.
  final AppleFoundationModelsBackend backend;

  @override
  final String id;

  @override
  Future<ProviderAvailability> availability() async {
    final afm = await backend.availability();
    if (!afm.systemAvailable) {
      return ProviderAvailability.unavailable(_unavailableReason(afm));
    }

    return const ProviderAvailability.available(
      capabilities: {
        ModelCapability.structuredGeneration,
        ModelCapability.streaming,
        ModelCapability.onDeviceInference,
      },
    );
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) => _generate(request, sessionId: null);

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) =>
      _streamChunks(request, sessionId: null);

  /// Opens a session that keeps the conversation between requests.
  ///
  /// Each request through the session continues the same native
  /// FoundationModels transcript, so the model sees the earlier prompts and
  /// replies. The session keeps the instructions of its first request.
  /// Requests on one session must not overlap.
  /// [AppleFoundationModelsSession.close] frees the native session. Without a
  /// session, every request starts from an empty transcript.
  ///
  /// The `fm` CLI backend has no sessions; requests through a session on it
  /// fail with [SeiseiErrorCode.unsupportedCapability].
  AppleFoundationModelsSession openSession() {
    return AppleFoundationModelsSession._(this, 'seisei-${_nextSessionId++}');
  }

  static int _nextSessionId = 0;

  Future<GenerationResponse<T>> _generate<T>(
    GenerationRequest<T> request, {
    required String? sessionId,
  }) async {
    await checkCanServe(request);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      abort.throwIfAborted();
      final Object? rawValue;
      try {
        rawValue = await abort.guard(
          backend.respond(
            _backendRequest(
              request,
              sessionId: sessionId,
              abortTrigger: abort.trigger,
            ),
          ),
        );
      } on Object catch (error) {
        throw _seiseiError(error, abort);
      }
      return GenerationResponse<T>(
        value: request.decodeValue(rawValue),
        providerId: id,
        finishReason: FinishReason.stop,
        rawValue: rawValue,
      );
    } finally {
      abort.close();
    }
  }

  /// Maps a backend failure onto a [SeiseiException].
  ///
  /// Native errors arrive as an [AppleFoundationModelsBackendException]
  /// whose code the plugin derives from the FoundationModels error; the
  /// message is checked too, for the CLI backend and older plugins.
  SeiseiException _seiseiError(Object error, GenerationAbort abort) {
    if (error is SeiseiException) return error;
    if (abort.isAborted) return abort.exception;
    final (code, message) = switch (error) {
      AppleFoundationModelsBackendException(:final code, :final message) => (
        code,
        message ?? code,
      ),
      ProcessException(:final message) => ('', message),
      UnsupportedError(:final message) => ('', message ?? '$error'),
      _ => ('', '$error'),
    };
    final text = '$code $message';
    bool has(List<String> needles) => needles.any(text.contains);
    final description = 'Apple Foundation Models failed: $message';
    if (error is UnsupportedError) {
      return SeiseiException(
        SeiseiErrorCode.unsupportedCapability,
        description,
        source: error,
      );
    }
    if (has(['rate_limited', 'rateLimited', 'concurrentRequests'])) {
      return RateLimitedException(description, source: error);
    }
    final seiseiCode = switch (text) {
      _ when has(['cancelled', 'CancellationError']) =>
        SeiseiErrorCode.cancelled,
      _ when has(['refused', 'guardrailViolation', 'refusal']) =>
        SeiseiErrorCode.refused,
      _ when has(['decode_failed', 'decodingFailure']) =>
        SeiseiErrorCode.decodeFailed,
      _
          when has([
            'context_window_exceeded',
            'exceededContextWindowSize',
          ]) =>
        SeiseiErrorCode.contextLengthExceeded,
      _ => SeiseiErrorCode.providerUnavailable,
    };
    return SeiseiException(seiseiCode, description, source: error);
  }

  Stream<GenerationChunk<T>> _streamChunks<T>(
    GenerationRequest<T> request, {
    required String? sessionId,
  }) async* {
    await checkCanServe(request, streaming: true);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      abort.throwIfAborted();
      yield* _stream(request, sessionId, abort);
    } finally {
      abort.close();
    }
  }

  Stream<GenerationChunk<T>> _stream<T>(
    GenerationRequest<T> request,
    String? sessionId,
    GenerationAbort abort,
  ) async* {
    Object? previousStructuredSnapshot;
    final backendRequest = _backendRequest(
      request,
      sessionId: sessionId,
      stream: true,
      abortTrigger: abort.trigger,
    );
    final structured = backendRequest.isStructured;
    final Stream<Object?> source;
    try {
      source = backend.stream(backendRequest);
    } on Object catch (error) {
      throw _seiseiError(error, abort);
    }
    final values = StreamIterator(source);
    try {
      while (await _next(values, abort)) {
        final rawValue = values.current;
        final done = _isDone(rawValue);
        final outputOps = _outputOps(
          rawValue,
          structured: structured,
          previous: previousStructuredSnapshot,
          done: done,
        );
        yield GenerationChunk<T>(
          providerId: id,
          delta: rawValue is String && !done ? rawValue : null,
          partialValue: _partialValue(
            request,
            rawValue,
            done: done,
            structured: structured,
          ),
          outputOps: outputOps,
          value: done ? request.decodeValue(_doneValue(rawValue)) : null,
          finishReason: done ? FinishReason.stop : null,
          rawValue: rawValue,
          isDone: done,
        );
        if (!done && structured && rawValue is! String) {
          previousStructuredSnapshot = rawValue;
        }
      }
    } finally {
      // Cancelling the subscription stops the native task.
      await values.cancel();
    }
  }

  /// Moves to the next backend value, or throws once the request aborts.
  Future<bool> _next(
    StreamIterator<Object?> values,
    GenerationAbort abort,
  ) async {
    try {
      return await abort.guard(values.moveNext());
    } on Object catch (error) {
      throw _seiseiError(error, abort);
    }
  }

  AppleFoundationModelsRequest _backendRequest<T>(
    GenerationRequest<T> request, {
    required String? sessionId,
    bool stream = false,
    Future<void>? abortTrigger,
  }) {
    final schema = request.schema;
    final instructions = [
      ?request.instructions,
      for (final message in request.messages)
        if (message.role == GenerationRole.system) ?message.text,
    ];
    return AppleFoundationModelsRequest(
      prompt: request.prompt,
      schema: schema == null
          ? null
          : const FoundationModelsSchemaEncoder().encodeObject(schema),
      instructions: instructions.isEmpty ? null : instructions.join('\n\n'),
      temperature: request.options.temperature,
      maximumResponseTokens: request.options.maxOutputTokens,
      stream: stream,
      abortTrigger: abortTrigger,
      sessionId: sessionId,
    );
  }

  bool _isDone(Object? rawValue) {
    return rawValue is Map && rawValue['done'] == true;
  }

  Object? _doneValue(Object? rawValue) {
    return rawValue is Map ? rawValue['value'] : rawValue;
  }

  List<ValueOp> _outputOps(
    Object? rawValue, {
    required bool structured,
    required Object? previous,
    required bool done,
  }) {
    if (done || !structured || rawValue is String) {
      return const [];
    }
    final baseline = previous ?? _emptySnapshotFor(rawValue);
    return diffJson(baseline, rawValue);
  }

  Object? _emptySnapshotFor(Object? rawValue) {
    return switch (rawValue) {
      Map<Object?, Object?> _ => const <Object?, Object?>{},
      List<Object?> _ => const <Object?>[],
      _ => null,
    };
  }

  T? _partialValue<T>(
    GenerationRequest<T> request,
    Object? rawValue, {
    required bool done,
    required bool structured,
  }) {
    if (done || rawValue is String || !structured) {
      return null;
    }
    return request.decodePartial(rawValue);
  }

  String _unavailableReason(AppleFoundationModelsAvailability availability) {
    const unavailable = 'Apple Foundation Models is unavailable.';
    return switch (availability.reason) {
      null || '' => unavailable,
      final reason => '$unavailable $reason',
    };
  }
}

/// A conversation with Apple Foundation Models that keeps its transcript
/// between requests. Open one with
/// [AppleFoundationModelsProvider.openSession].
///
/// Use it as a [SeiseiProvider]: each [generate] or [stream] call continues
/// the same native session. Call [close] when the conversation ends.
final class AppleFoundationModelsSession implements SeiseiProvider {
  AppleFoundationModelsSession._(this.provider, this.sessionId);

  /// The provider this session runs on.
  final AppleFoundationModelsProvider provider;

  /// The native session's id.
  final String sessionId;

  var _closed = false;

  @override
  String get id => provider.id;

  @override
  Future<ProviderAvailability> availability() => provider.availability();

  @override
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request) {
    _checkOpen();
    return provider._generate(request, sessionId: sessionId);
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) {
    _checkOpen();
    return provider._streamChunks(request, sessionId: sessionId);
  }

  /// Frees the native session. Requests after this throw a [StateError].
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await provider.backend.closeSession(sessionId);
  }

  void _checkOpen() {
    if (_closed) {
      throw StateError('This Apple Foundation Models session is closed.');
    }
  }
}
