import 'dart:async';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_gemini/src/message.dart';
import 'package:seisei_http/seisei_http.dart';

/// Seisei provider for the Google Gemini API
/// (`models/{model}:generateContent` and `:streamGenerateContent`).
///
/// It is a cloud provider: it never reports
/// [ModelCapability.onDeviceInference] and only serves requests whose
/// [GenerationRequest.privacyPolicy] is [PrivacyPolicy.cloudAllowed].
///
/// The API key is the app's to supply, for example the user's own key. The
/// provider sends it in the `x-goog-api-key` header and never logs it or
/// puts it in an error message.
final class GeminiProvider implements SeiseiProvider {
  /// Creates a provider for [model], such as `gemini-3.8-flash`.
  ///
  /// [baseUrl] defaults to the Gemini API ([defaultBaseUrl]); point it at a
  /// proxy that speaks the same API if you have one.
  ///
  /// [capabilities] lists what the model supports. It defaults to
  /// [defaultCapabilities]. [ModelCapability.onDeviceInference] is always
  /// removed.
  GeminiProvider({
    required this.model,
    required String apiKey,
    Uri? baseUrl,
    this.headers = const {},
    RetryPolicy? retry,
    this.id = 'gemini',
    Set<ModelCapability>? capabilities,
    http.Client? httpClient,
  }) : _apiKey = apiKey.trim(),
       baseUrl = baseUrl ?? defaultBaseUrl,
       capabilities = Set.unmodifiable(
         (capabilities ?? defaultCapabilities).difference({
           ModelCapability.onDeviceInference,
         }),
       ),
       _http = ModelHttpClient(
         service: 'the Gemini API',
         retry: retry,
         httpClient: httpClient,
       );

  /// The Gemini API base URL, version included.
  static final Uri defaultBaseUrl = Uri.parse(
    'https://generativelanguage.googleapis.com/v1beta',
  );

  /// Capabilities reported when none are configured.
  static final Set<ModelCapability> defaultCapabilities = Set.unmodifiable({
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.toolCalling,
    ModelCapability.multiTurn,
    ModelCapability.imageInput,
    ModelCapability.stopSequences,
    ModelCapability.seed,
  });

  /// [GenerationRequest.metadata] key for extra request body fields Seisei
  /// has no typed option for, such as `safetySettings`, `toolConfig` or
  /// `generationConfig: {'thinkingConfig': {...}}`. They are merged into
  /// the body before Seisei's own fields; `generationConfig` is merged key
  /// by key.
  static const requestOptionsMetadataKey = 'seisei.gemini.requestOptions';

  /// [GenerationResponse.metadata] key for the candidate's finish reason.
  static const finishReasonMetadataKey = 'seisei.gemini.finishReason';

  /// [GenerationResponse.metadata] key for the reported `usageMetadata`.
  static const usageMetadataKey = 'seisei.gemini.usage';

  /// Thought signature sent on a replayed function call whose real
  /// signature this provider no longer has, such as one restored from
  /// storage. The Gemini API documents it for history it did not produce.
  static const fallbackThoughtSignature = 'skip_thought_signature_validator';

  @override
  final String id;

  /// Model name, as in `models/{model}`.
  final String model;

  /// Base URL that `models/{model}:...` is resolved against.
  final Uri baseUrl;

  /// Extra headers sent with every request.
  final Map<String, String> headers;

  /// Retries for rate limits and transient server errors, or `null` to fail
  /// on the first error.
  RetryPolicy? get retry => _http.retry;

  /// Capabilities of the configured model.
  final Set<ModelCapability> capabilities;

  final String _apiKey;
  final ModelHttpClient _http;

  /// Parts of recent replies that called functions, keyed by the first
  /// tool call id, so a tool loop can send them back with their thought
  /// signatures, which [GenerationMessage] does not carry.
  final _replayed = <String, List<Map<String, Object?>>>{};
  static const _replayLimit = 32;

  /// Prefix of tool call ids made up here when the API sends none. They are
  /// never sent back to the API.
  static const _localIdPrefix = 'seisei-gemini-';
  final _random = math.Random();

  /// The URL a non-streamed request is sent to.
  Uri get generateUrl => _url('generateContent');

  /// The URL a streamed request is sent to.
  Uri get streamUrl => _url('streamGenerateContent', sse: true);

  Uri _url(String method, {bool sse = false}) {
    final base = baseUrl.path.endsWith('/') ? baseUrl.path : '${baseUrl.path}/';
    return baseUrl.replace(
      path: '${base}models/$model:$method',
      queryParameters: sse
          ? {...baseUrl.queryParameters, 'alt': 'sse'}
          : (baseUrl.queryParameters.isEmpty ? null : baseUrl.queryParameters),
    );
  }

  /// Closes the HTTP client if this provider created it.
  void close() => _http.close();

  /// Reports configuration readiness without contacting the API.
  @override
  Future<ProviderAvailability> availability() async {
    if (model.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No model is configured for the Gemini provider.',
      );
    }
    if (_apiKey.isEmpty) {
      return const ProviderAvailability.unavailable(_noApiKey);
    }
    return ProviderAvailability.available(capabilities: capabilities);
  }

  static const _noApiKey = 'No API key is configured for the Gemini provider.';

  /// A missing key needs the user, so it is not reported as an outage.
  void _checkApiKey() {
    if (_apiKey.isEmpty) {
      throw const SeiseiException(SeiseiErrorCode.unauthorized, _noApiKey);
    }
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    _checkApiKey();
    await checkCanServe(request);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    final JsonMap json;
    try {
      json = await _http.post(
        generateUrl,
        body: _body(request),
        headers: _headers,
        abort: abort,
        onFailure: _httpError,
      );
    } finally {
      abort.close();
    }
    final reply = _ReplyBuilder()..add(json);
    return _response(request, _message(reply, raw: json));
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    _checkApiKey();
    await checkCanServe(request, streaming: true);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      yield* _stream(request, abort);
    } finally {
      abort.close();
    }
  }

  Stream<GenerationChunk<T>> _stream<T>(
    GenerationRequest<T> request,
    GenerationAbort abort,
  ) async* {
    final chunks = ReplyStream(request, providerId: id);
    final reply = _ReplyBuilder();
    await for (final event in _http.postForEvents(
      streamUrl,
      body: _body(request),
      headers: _headers,
      abort: abort,
      onFailure: _httpError,
    )) {
      if (event['error'] case final JsonMap error) {
        throw _apiError(HttpFailure((error['code'] as num?)?.toInt() ?? 500), {
          ...error,
        });
      }
      final text = reply.add(event);
      if (text.isNotEmpty) yield chunks.add(text, rawValue: event);
    }
    if (reply.finishReason == null && reply.blockReason == null) {
      throw const SeiseiException(
        SeiseiErrorCode.network,
        'The Gemini API ended the stream before the reply was complete.',
      );
    }
    yield GenerationChunk<T>.done(_response(request, _message(reply)));
  }

  Map<String, String> _headers() => {'x-goog-api-key': _apiKey, ...headers};

  Map<String, Object?> _body<T>(GenerationRequest<T> request) {
    final extra = switch (request.metadata[requestOptionsMetadataKey]) {
      final JsonMap map => map,
      _ => const <String, Object?>{},
    };
    final schema = request.schema;
    final options = request.options;
    final system = [
      ?request.instructions,
      for (final message in request.messages)
        if (message.role == GenerationRole.system) ?message.text,
    ];
    final generationConfig = {
      if (extra['generationConfig'] case final JsonMap config) ...config,
      'temperature': ?options.temperature,
      'maxOutputTokens': ?options.maxOutputTokens,
      if (options.stopSequences.isNotEmpty)
        'stopSequences': options.stopSequences,
      'seed': ?options.seed,
      if (schema != null) ...{
        'responseMimeType': 'application/json',
        'responseJsonSchema': schema.toJsonSchema(),
      },
    };
    return {
      ...extra,
      if (system.isNotEmpty)
        'systemInstruction': {
          'parts': [_text(system.join('\n\n'))],
        },
      'contents': _contents(request.messages),
      if (request.tools.isNotEmpty)
        'tools': [
          {
            'functionDeclarations': [
              for (final tool in request.tools)
                {
                  'name': tool.name,
                  'description': tool.description,
                  if (tool.parameters.isNotEmpty)
                    'parametersJsonSchema': tool.parameters,
                },
            ],
          },
        ],
      if (generationConfig.isNotEmpty) 'generationConfig': generationConfig,
    };
  }

  /// Maps Seisei messages to Gemini `contents`. System messages go to
  /// `systemInstruction`; consecutive turns with the same role are merged,
  /// so parallel function responses share one user turn as the API expects.
  List<Map<String, Object?>> _contents(List<GenerationMessage> messages) {
    final turns = <({String role, List<Map<String, Object?>> parts})>[];
    for (final message in messages) {
      final role = switch (message.role) {
        GenerationRole.system => null,
        GenerationRole.assistant => 'model',
        GenerationRole.user || GenerationRole.tool => 'user',
      };
      final parts = role == null ? null : _parts(message);
      if (role == null || parts == null || parts.isEmpty) continue;
      if (turns.isNotEmpty && turns.last.role == role) {
        turns.last.parts.addAll(parts);
      } else {
        turns.add((role: role, parts: [...parts]));
      }
    }
    return [
      for (final turn in turns) {'role': turn.role, 'parts': turn.parts},
    ];
  }

  /// The Gemini `parts` for one message.
  List<Map<String, Object?>>? _parts(GenerationMessage message) {
    switch (message.role) {
      case GenerationRole.system:
        return null;
      case GenerationRole.user:
        return [
          for (final image in message.images) _image(image),
          if (message.text case final text?
              when text.isNotEmpty || message.images.isEmpty)
            _text(text),
        ];
      case GenerationRole.assistant:
        final calls = message.toolCalls;
        if (calls.isNotEmpty) {
          if (_replayed[calls.first.id] case final replay?) return replay;
        }
        return [
          if (message.text case final text? when text.isNotEmpty) _text(text),
          for (final (index, call) in calls.indexed)
            {
              'functionCall': {
                if (!call.id.startsWith(_localIdPrefix)) 'id': call.id,
                'name': call.name,
                'args': call.arguments,
              },
              if (index == 0) 'thoughtSignature': fallbackThoughtSignature,
            },
        ];
      case GenerationRole.tool:
        final result = message.toolResult!;
        return [
          {
            'functionResponse': {
              if (!result.callId.startsWith(_localIdPrefix))
                'id': result.callId,
              'name': result.name,
              'response': {
                result.isError ? 'error' : 'result': result.content,
              },
            },
          },
        ];
    }
  }

  static Map<String, Object?> _text(String text) => {'text': text};

  static Map<String, Object?> _image(GenerationImage image) {
    return switch (image.url) {
      final url? => {
        'fileData': {
          'mimeType': _imageMimeType(url),
          'fileUri': url.toString(),
        },
      },
      null when image.mimeType == 'image/gif' => throw _noGif,
      null => {
        'inlineData': {'mimeType': image.mimeType, 'data': image.base64Data},
      },
    };
  }

  static const _noGif = SeiseiException(
    SeiseiErrorCode.invalidRequest,
    'The Gemini API does not take GIF images. Send a PNG, JPEG or WebP.',
  );

  /// The API wants a media type next to every file URL, and an image URL
  /// carries none, so it is read from the path. `image/jpeg` is the guess
  /// for a path without a known extension. GIF is not supported.
  static String _imageMimeType(Uri url) {
    final path = url.path.toLowerCase();
    if (path.endsWith('.gif')) throw _noGif;
    return switch (path.substring(path.lastIndexOf('.') + 1)) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'bmp' => 'image/bmp',
      'heic' => 'image/heic',
      'heif' => 'image/heif',
      _ => 'image/jpeg',
    };
  }

  GeminiMessage _message(_ReplyBuilder reply, {Object? raw}) {
    final parts = reply.parts;
    final texts = [
      for (final part in parts)
        if (part['text'] case final String text when part['thought'] != true)
          text,
    ];
    final toolCalls = <ToolCall>[];
    for (final part in parts) {
      final call = part['functionCall'];
      if (call is! Map) continue;
      final id = call['id'];
      toolCalls.add(
        ToolCall(
          id: id is String && id.isNotEmpty ? id : _localId(),
          name: call['name'] as String? ?? '',
          arguments: switch (call['args']) {
            final JsonMap args => args,
            _ => const {},
          },
        ),
      );
    }
    if (toolCalls.isNotEmpty) {
      _replayed[toolCalls.first.id] = parts;
      if (_replayed.length > _replayLimit) {
        _replayed.remove(_replayed.keys.first);
      }
    }
    return GeminiMessage(
      text: texts.isEmpty ? null : texts.join(),
      toolCalls: toolCalls,
      parts: parts,
      finishReason: reply.finishReason,
      blockReason: reply.blockReason,
      model: reply.model,
      usage: reply.usage,
      raw: raw,
    );
  }

  String _localId() =>
      '$_localIdPrefix${_random.nextInt(1 << 30).toRadixString(16)}';

  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    GeminiMessage message,
  ) {
    if (message.blockReason != null ||
        _refusals.contains(message.finishReason)) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'Gemini blocked the '
        '${message.blockReason != null ? 'prompt' : 'reply'} '
        '(${message.blockReason ?? message.finishReason}).',
        source: message,
      );
    }
    final metadata = {
      finishReasonMetadataKey: ?message.finishReason,
      if (message.usage.isNotEmpty) usageMetadataKey: message.usage,
    };
    final usage = message.usage.isEmpty ? null : _usage(message.usage);
    final finishReason = switch (message.finishReason) {
      null => null,
      'STOP' when message.toolCalls.isNotEmpty => FinishReason.toolCalls,
      'STOP' => FinishReason.stop,
      'MAX_TOKENS' || 'CONTINUATION' => FinishReason.length,
      _ => FinishReason.other,
    };
    if (_failures.contains(message.finishReason)) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'Gemini wrote a reply that cannot be used (${message.finishReason}).',
        source: message,
      );
    }
    final isEmpty = (message.text ?? '').isEmpty && message.toolCalls.isEmpty;
    if (isEmpty && (finishReason == null || finishReason == .other)) {
      throw SeiseiException(
        SeiseiErrorCode.providerUnavailable,
        'Gemini sent no reply (${message.finishReason ?? 'no candidate'}).',
        source: message,
      );
    }
    return request.buildResponse(
      text: message.text,
      toolCalls: message.toolCalls,
      providerId: id,
      finishReason: finishReason,
      usage: usage,
      rawValue: message,
      metadata: metadata,
    );
  }

  /// Finish reasons that mean a safety or policy filter stopped the reply.
  static const _refusals = {
    'SAFETY',
    'RECITATION',
    'BLOCKLIST',
    'PROHIBITED_CONTENT',
    'SPII',
    'IMAGE_SAFETY',
    'IMAGE_PROHIBITED_CONTENT',
    'IMAGE_RECITATION',
    'LANGUAGE',
    'ESCALATION',
    'PUP_LIMITED_DISABLED',
  };

  /// Finish reasons that mean the model wrote something unusable.
  static const _failures = {
    'MALFORMED_FUNCTION_CALL',
    'MALFORMED_RESPONSE',
    'UNEXPECTED_TOOL_CALL',
    'TOO_MANY_TOOL_CALLS',
    'MISSING_THOUGHT_SIGNATURE',
  };

  static GenerationUsage _usage(Map<String, Object?> usage) {
    int? count(String key) => (usage[key] as num?)?.toInt();
    final candidates = count('candidatesTokenCount');
    final thoughts = count('thoughtsTokenCount');
    return GenerationUsage(
      inputTokens: count('promptTokenCount'),
      outputTokens: candidates == null && thoughts == null
          ? null
          : (candidates ?? 0) + (thoughts ?? 0),
    );
  }

  SeiseiException _httpError(HttpFailure failure) =>
      _apiError(failure, failure.error);

  /// Maps a Google API `error` object, from an HTTP error body or a stream
  /// event, to a [SeiseiException].
  static SeiseiException _apiError(HttpFailure failure, JsonMap error) {
    final grpcStatus = error['status']?.toString();
    final detail = error['message']?.toString() ?? '';
    final details = [
      if (error['details'] case final List<Object?> list)
        ...list.whereType<JsonMap>(),
    ];
    // The prepaid credit is used up, whatever status comes with it.
    final isOutOfCredit = failure.status == 402;
    final code = switch (grpcStatus) {
      _ when isOutOfCredit => SeiseiErrorCode.rateLimited,
      _ when details.any((d) => d['reason'] == 'API_KEY_INVALID') =>
        SeiseiErrorCode.unauthorized,
      'INVALID_ARGUMENT'
          when detail.contains('token count') && detail.contains('exceeds') =>
        SeiseiErrorCode.contextLengthExceeded,
      'RESOURCE_EXHAUSTED' => SeiseiErrorCode.rateLimited,
      'UNAUTHENTICATED' || 'PERMISSION_DENIED' => SeiseiErrorCode.unauthorized,
      'DEADLINE_EXCEEDED' => SeiseiErrorCode.timeout,
      _ => null,
    };
    return failure.toException(
      'The Gemini API returned HTTP ${failure.status}'
      '${grpcStatus == null ? '' : ' ($grpcStatus)'}'
      '${detail.isEmpty ? '.' : ': $detail'}',
      code: code,
      retryAfter: _retryDelay(details),
      isQuota: isOutOfCredit || _isDailyQuota(details),
      source: error.isEmpty ? null : error,
    );
  }

  /// Whether a `google.rpc.QuotaFailure` detail names a per-day quota, which
  /// a short wait does not refill.
  static bool _isDailyQuota(List<JsonMap> details) => details.any(
    (detail) => switch (detail['violations']) {
      final List<Object?> violations => violations.whereType<JsonMap>().any(
        (violation) => '${violation['quotaId']}'.contains('PerDay'),
      ),
      _ => false,
    },
  );

  /// Reads `retryDelay` (such as `"37s"`) from a `google.rpc.RetryInfo`
  /// error detail.
  static Duration? _retryDelay(List<JsonMap> details) {
    for (final detail in details) {
      if (detail['retryDelay'] case final String delay) {
        final seconds = double.tryParse(delay.replaceFirst(RegExp(r's$'), ''));
        if (seconds != null) {
          return Duration(milliseconds: (seconds * 1000).round());
        }
      }
    }
    return null;
  }
}

/// Assembles one reply from a `generateContent` response, or from the
/// responses of a stream, each of which carries new parts.
final class _ReplyBuilder {
  final parts = <Map<String, Object?>>[];
  String? finishReason;
  String? blockReason;
  String? model;
  Map<String, Object?> usage = const {};

  /// Adds one response and returns the reply text it adds.
  String add(Map<String, Object?> response) {
    model = response['modelVersion'] as String? ?? model;
    if (response['usageMetadata'] case final JsonMap u) {
      usage = u;
    }
    if (response['promptFeedback'] case final JsonMap f) {
      blockReason = f['blockReason'] as String? ?? blockReason;
    }
    final candidate = switch (response['candidates']) {
      [final JsonMap first, ...] => first,
      _ => null,
    };
    if (candidate == null) return '';
    finishReason = candidate['finishReason'] as String? ?? finishReason;
    final content = candidate['content'];
    final incoming = content is Map ? content['parts'] : null;
    if (incoming is! List) return '';
    final text = StringBuffer();
    for (final part in incoming.whereType<JsonMap>()) {
      final next = {...part};
      final value = next['text'];
      final isThought = next['thought'] == true;
      if (value is String && !isThought) text.write(value);
      final last = parts.isEmpty ? null : parts.last;
      // Join adjacent text deltas of the same kind. A signature belongs to
      // the part it came in, so a signed part is never joined to another.
      if (value is String &&
          last != null &&
          last['text'] is String &&
          (last['thought'] == true) == isThought &&
          !last.containsKey('thoughtSignature') &&
          !next.containsKey('thoughtSignature')) {
        last['text'] = '${last['text']}$value';
      } else {
        parts.add(next);
      }
    }
    return text.toString();
  }
}
