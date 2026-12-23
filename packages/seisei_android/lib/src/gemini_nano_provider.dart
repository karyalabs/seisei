import 'dart:async';

import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_android/src/backend.dart';
import 'package:seisei_android/src/json_structured_output.dart';

/// Seisei provider backed by Gemini Nano, the on-device model Android
/// exposes through the ML Kit GenAI Prompt API.
///
/// Inference never leaves the device, so every [PrivacyPolicy] is accepted.
/// The provider serves single-turn requests: instructions and system
/// messages go ahead of the prompt, and `temperature`, `seed` and the
/// output limit go to the model. Gemini Nano takes a temperature from 0 to
/// 1, so a higher one is sent as 1. Conversations, stop sequences and tools
/// need capabilities it does not report, so a router skips it and a direct
/// call fails with [SeiseiErrorCode.unsupportedCapability].
///
/// Gemini Nano has no runtime JSON schema input. For a request with a
/// [GenerationRequest.schema], the provider puts the schema in the prompt,
/// validates the reply against it and retries once with the validation
/// errors. A second bad reply fails with [SeiseiErrorCode.decodeFailed], and
/// one cut off at the output limit with [SeiseiErrorCode.truncated]. The
/// model is not constrained while decoding, so this is best effort, always
/// validated.
final class GeminiNanoProvider implements SeiseiProvider {
  /// Creates a Gemini Nano provider.
  const GeminiNanoProvider({
    required this.backend,
    this.config = const GeminiNanoConfig(),
  });

  /// The provider id.
  static const providerId = 'android_gemini_nano';

  /// Unavailable reason: not Android, or Android below API 26.
  static const reasonUnsupportedOs = 'android_unsupported_os';

  /// Unavailable reason: the device has no Gemini Nano.
  static const reasonUnsupportedDevice = 'gemini_nano_unsupported_device';

  /// Unavailable reason: the model can be downloaded with [download].
  static const reasonNotDownloaded = 'gemini_nano_not_downloaded';

  /// Unavailable reason: the model is downloading.
  static const reasonDownloading = 'gemini_nano_downloading';

  /// Unavailable reason: AICore is unreachable or still configuring.
  static const reasonNotReady = 'aicore_not_ready';

  /// Backend used by this provider.
  final GeminiNanoBackend backend;

  /// Model selection and default sampling.
  final GeminiNanoConfig config;

  @override
  String get id => providerId;

  /// Capabilities reported while the model is available.
  static final Set<ModelCapability> capabilities = Set.unmodifiable({
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.onDeviceInference,
    ModelCapability.seed,
  });

  /// Reports the model as available only once it is downloaded. Otherwise
  /// the reason is one of the `reason*` constants, so apps and routers can
  /// branch on it; [reasonNotDownloaded] means [download] can fix it.
  @override
  Future<ProviderAvailability> availability() async {
    final GeminiNanoStatus status;
    try {
      status = await backend.status(config);
    } on Object {
      return const ProviderAvailability.unavailable(reasonNotReady);
    }
    return switch (status) {
      GeminiNanoStatus.available => ProviderAvailability.available(
        capabilities: capabilities,
      ),
      GeminiNanoStatus.downloadable => const ProviderAvailability.unavailable(
        reasonNotDownloaded,
      ),
      GeminiNanoStatus.downloading => const ProviderAvailability.unavailable(
        reasonDownloading,
      ),
      GeminiNanoStatus.unavailable => const ProviderAvailability.unavailable(
        reasonUnsupportedDevice,
      ),
      GeminiNanoStatus.unsupportedOs => const ProviderAvailability.unavailable(
        reasonUnsupportedOs,
      ),
      GeminiNanoStatus.notReady => const ProviderAvailability.unavailable(
        reasonNotReady,
      ),
    };
  }

  /// Downloads the model. Apps call this from their own UI; [generate]
  /// never downloads.
  Stream<GeminiNanoDownloadEvent> download() => backend.download(config);

  /// Loads the model ahead of the first request.
  Future<void> warmup() => backend.warmup(config);

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    await checkCanServe(request);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      abort.throwIfAborted();
      final schema = request.schema;
      final output = schema == null ? null : JsonStructuredOutput(schema);
      final reply = await _generate(request, output?.preamble(), abort);
      try {
        return _response(request, output, reply);
      } on SeiseiException catch (error) {
        // Trying again does not help a reply that hit the output limit.
        if (output == null || error.code != SeiseiErrorCode.decodeFailed) {
          rethrow;
        }
        final retry = output.retryPreamble(reply.text, error.message);
        return _response(
          request,
          output,
          await _generate(request, retry, abort),
        );
      }
    } finally {
      abort.close();
    }
  }

  /// Streams text deltas, then one chunk with the decoded value.
  ///
  /// A structured reply also streams partial values and output ops as the
  /// JSON is written. It is validated at the end, without a retry.
  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await checkCanServe(request, streaming: true);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    final schema = request.schema;
    final output = schema == null ? null : JsonStructuredOutput(schema);
    final reply = ReplyStream(request, providerId: id);
    FinishReason? finishReason;
    StreamIterator<GeminiNanoReply>? pieces;
    try {
      abort.throwIfAborted();
      pieces = StreamIterator(
        backend.stream(_request(request, output?.preamble(), abort)),
      );
      while (await _guard(pieces.moveNext(), abort)) {
        final piece = pieces.current;
        finishReason = piece.finishReason ?? finishReason;
        if (piece.text.isNotEmpty) yield reply.add(piece.text);
      }
      yield GenerationChunk.done(
        _response(
          request,
          output,
          GeminiNanoReply(reply.text ?? '', finishReason: finishReason),
        ),
      );
    } finally {
      // Cancelling the subscription stops native inference.
      await pieces?.cancel();
      abort.close();
    }
  }

  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    JsonStructuredOutput? output,
    GeminiNanoReply reply,
  ) => request.buildResponse(
    providerId: id,
    text: output?.extractObject(reply.text) ?? reply.text,
    finishReason: reply.finishReason,
    rawValue: reply.text,
  );

  Future<GeminiNanoReply> _generate<T>(
    GenerationRequest<T> request,
    String? preamble,
    GenerationAbort abort,
  ) {
    return _guard(
      Future.sync(() => backend.generate(_request(request, preamble, abort))),
      abort,
    );
  }

  GeminiNanoRequest _request<T>(
    GenerationRequest<T> request,
    String? preamble,
    GenerationAbort abort,
  ) {
    final parts = [
      ?request.instructions,
      for (final message in request.messages)
        if (message.role == GenerationRole.system) ?message.text,
      ?preamble,
      request.prompt,
    ];
    return GeminiNanoRequest(
      prompt: parts.join('\n\n'),
      config: config,
      temperature: request.options.temperature?.clamp(0.0, 1.0),
      seed: request.options.seed,
      maxOutputTokens: request.options.maxOutputTokens,
      abortTrigger: abort.trigger,
    );
  }

  /// Awaits [future], failing with the abort's exception once the request
  /// times out or is cancelled, and mapping backend failures.
  Future<R> _guard<R>(Future<R> future, GenerationAbort abort) async {
    try {
      return await abort.guard(future);
    } on SeiseiException {
      rethrow;
    } on Object catch (error) {
      if (abort.isAborted) throw abort.exception;
      final (code, message) = switch (error) {
        GeminiNanoException(:final code, :final message) => (code, message),
        _ => ('', '$error'),
      };
      final description = 'Gemini Nano failed: $code ${message ?? ''}'.trim();
      throw switch (code) {
        'BUSY' => RateLimitedException(description, source: error),
        'PER_APP_BATTERY_USE_QUOTA_EXCEEDED' => RateLimitedException(
          description,
          isQuota: true,
          source: error,
        ),
        _ => SeiseiException(
          switch (code) {
            'CANCELLED' => SeiseiErrorCode.cancelled,
            'REQUEST_TOO_LARGE' => SeiseiErrorCode.contextLengthExceeded,
            'REQUEST_TOO_SMALL' => SeiseiErrorCode.invalidRequest,
            // The request, the reply or both failed a policy check.
            'REQUEST_PROCESSING_ERROR' ||
            'RESPONSE_PROCESSING_ERROR' ||
            'RESPONSE_GENERATION_ERROR' => SeiseiErrorCode.refused,
            _ => SeiseiErrorCode.providerUnavailable,
          },
          description,
          source: error,
        ),
      };
    }
  }
}
