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
///
/// Foundation Models takes a temperature from 0 to 1, so a higher one is
/// sent as 1. It ends a reply that reaches the output limit without saying
/// so, so a request that sets one gets no finish reason.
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
    final AppleFoundationModelsAvailability afm;
    try {
      afm = await backend.availability();
    } on Object catch (error) {
      // Off Apple platforms there is no plugin or CLI to ask.
      return ProviderAvailability.unavailable(
        'Apple Foundation Models is unavailable. $error',
      );
    }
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
  ) => _generate(request);

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) =>
      _streamChunks(request);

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
    return AppleFoundationModelsSession._(
      this,
      'seisei-$_run-${_nextSessionId++}',
    );
  }

  static int _nextSessionId = 0;

  /// Tells this run's sessions from those of the run before a hot restart,
  /// which the native side still holds.
  static final String _run = DateTime.now().microsecondsSinceEpoch
      .toRadixString(36);

  Future<GenerationResponse<T>> _generate<T>(
    GenerationRequest<T> request, {
    AppleFoundationModelsSession? session,
  }) async {
    await checkCanServe(request);
    // It may have been closed during the check.
    session?._checkOpen();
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
              sessionId: session?.sessionId,
              abortTrigger: abort.trigger,
            ),
          ),
        );
      } on Object catch (error) {
        throw _seiseiError(error, abort);
      }
      return GenerationResponse<T>(
        value: _decode(request, rawValue),
        providerId: id,
        finishReason: _finishReason(request),
        rawValue: rawValue,
      );
    } finally {
      abort.close();
    }
  }

  /// Decodes a finished reply. The CLI, and a native reply that is not valid
  /// JSON, arrive as text even when the request is structured.
  T _decode<T>(GenerationRequest<T> request, Object? rawValue) =>
      rawValue is String
      ? request.decodeText(rawValue)
      : request.decodeValue(rawValue);

  /// Foundation Models does not report a reply cut off at the output limit,
  /// so with a limit set the reason is unknown.
  FinishReason? _finishReason(GenerationRequest<Object?> request) =>
      request.options.maxOutputTokens == null ? FinishReason.stop : null;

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
            'contextSizeExceeded',
          ]) =>
        SeiseiErrorCode.contextLengthExceeded,
      _ when code == 'timeout' => SeiseiErrorCode.timeout,
      _ => SeiseiErrorCode.providerUnavailable,
    };
    return SeiseiException(seiseiCode, description, source: error);
  }

  Stream<GenerationChunk<T>> _streamChunks<T>(
    GenerationRequest<T> request, {
    AppleFoundationModelsSession? session,
  }) async* {
    await checkCanServe(request, streaming: true);
    // It may have been closed during the check.
    session?._checkOpen();
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      abort.throwIfAborted();
      yield* _stream(request, session?.sessionId, abort);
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
        if (rawValue is AppleFoundationModelsDone) {
          yield GenerationChunk<T>(
            providerId: id,
            value: _decode(request, rawValue.value),
            finishReason: _finishReason(request),
            rawValue: rawValue.value,
            isDone: true,
          );
          return;
        }
        final outputOps = _outputOps(
          rawValue,
          structured: structured,
          previous: previousStructuredSnapshot,
        );
        yield GenerationChunk<T>(
          providerId: id,
          delta: rawValue is String ? rawValue : null,
          partialValue: rawValue is String || !structured
              ? null
              : request.decodePartial(rawValue),
          outputOps: outputOps,
          rawValue: rawValue,
        );
        if (structured && rawValue is! String) {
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
      schema: schema == null ? null : _encodeSchema(schema),
      instructions: instructions.isEmpty ? null : instructions.join('\n\n'),
      temperature: request.options.temperature?.clamp(0.0, 1.0),
      maximumResponseTokens: request.options.maxOutputTokens,
      stream: stream,
      abortTrigger: abortTrigger,
      sessionId: sessionId,
    );
  }

  Map<String, Object?> _encodeSchema(ObjectSchema schema) {
    try {
      return const FoundationModelsSchemaEncoder().encodeObject(schema);
    } on Object catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.unsupportedCapability,
        'Apple Foundation Models cannot take this schema: $error',
        source: error,
      );
    }
  }

  List<ValueOp> _outputOps(
    Object? rawValue, {
    required bool structured,
    required Object? previous,
  }) {
    if (!structured || rawValue is String) {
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
    return provider._generate(request, session: this);
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) {
    _checkOpen();
    return provider._streamChunks(request, session: this);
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
