import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:seisei/seisei.dart';
import 'package:seisei_gemini/src/message.dart';
import 'package:seisei_gemini/src/partial_json.dart';
import 'package:seisei_gemini/src/retry.dart';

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
    required this._apiKey,
    Uri? baseUrl,
    this.headers = const {},
    this.retry,
    this.id = 'gemini',
    Set<ModelCapability>? capabilities,
    http.Client? httpClient,
  }) : baseUrl = baseUrl ?? defaultBaseUrl,
       capabilities = Set.unmodifiable(
         (capabilities ?? defaultCapabilities).difference({
           ModelCapability.onDeviceInference,
         }),
       ),
       _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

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
  final GeminiRetryPolicy? retry;

  /// Capabilities of the configured model.
  final Set<ModelCapability> capabilities;

  final String _apiKey;
  final http.Client _client;
  final bool _ownsClient;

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
  void close() {
    if (_ownsClient) _client.close();
  }

  /// Reports configuration readiness without contacting the API.
  @override
  Future<ProviderAvailability> availability() async {
    if (model.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No model is configured for the Gemini provider.',
      );
    }
    if (_apiKey.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No API key is configured for the Gemini provider.',
      );
    }
    return ProviderAvailability.available(capabilities: capabilities);
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    await _check(request);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    final String body;
    try {
      final response = await _send(request, stream: false, abort: abort);
      body = await abort.guard(response.stream.bytesToString());
    } on SeiseiException {
      rethrow;
    } on Object catch (error) {
      throw abort.isAborted ? abort.exception : _unreachable(error);
    } finally {
      abort.close();
    }

    final decoded = _decodeJson(body);
    if (decoded is! Map) {
      throw const SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The Gemini response is not a JSON object.',
      );
    }
    final reply = _ReplyBuilder()..add(_stringKeyed(decoded));
    return _response(request, _message(reply, raw: decoded));
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await _check(request, additional: {ModelCapability.streaming});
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
    final response = await _send(request, stream: true, abort: abort);
    final reply = _ReplyBuilder();
    final parser = request.schema == null ? null : PartialJsonParser();
    Object? previousSnapshot;

    await for (final data in _serverSentData(
      response.stream,
      onError: (error) => abort.isAborted
          ? abort.exception
          : SeiseiException(
              SeiseiErrorCode.providerUnavailable,
              'The connection to $streamUrl was lost while streaming.',
              source: error,
            ),
    )) {
      final event = _decodeJson(data);
      if (event is! Map) continue;
      if (event['error'] != null) {
        throw _apiError(event['error'], status: null);
      }
      final text = reply.add(_stringKeyed(event));
      if (text.isEmpty) continue;
      var ops = const <ValueOp>[];
      T? partialValue;
      if (parser?.add(text) case final snapshot?) {
        ops = diffJson(
          previousSnapshot ?? _emptySnapshotFor(snapshot),
          snapshot,
        );
        previousSnapshot = snapshot;
        partialValue = _tryDecode(request, snapshot);
      }
      yield GenerationChunk<T>(
        providerId: id,
        delta: text,
        partialValue: partialValue,
        outputOps: ops,
        rawValue: event,
      );
    }

    final result = _response(request, _message(reply));
    yield GenerationChunk<T>(
      providerId: id,
      value: result.hasValue ? result.value : null,
      toolCalls: result.toolCalls,
      finishReason: result.finishReason,
      usage: result.usage,
      rawValue: result.rawValue,
      isDone: true,
    );
  }

  Future<void> _check<T>(
    GenerationRequest<T> request, {
    Set<ModelCapability> additional = const {},
  }) async {
    final available = await availability();
    if (!available.isAvailable) {
      throw SeiseiException(
        SeiseiErrorCode.providerUnavailable,
        available.reason ?? 'The Gemini provider is unavailable.',
      );
    }
    final unsupported = {
      ...request.requiredCapabilities,
      ...additional,
    }.difference(available.capabilities);
    if (unsupported.isNotEmpty) {
      throw UnsupportedCapabilityException(
        providerId: id,
        unsupportedCapabilities: unsupported,
      );
    }
    if (request.privacyPolicy != PrivacyPolicy.cloudAllowed) {
      throw PrivacyPolicyRejectedException(request.privacyPolicy, id);
    }
  }

  /// Sends [request] and returns a successful response, retrying under
  /// [retry]. Fails with a [SeiseiException].
  Future<http.StreamedResponse> _send<T>(
    GenerationRequest<T> request, {
    required bool stream,
    required GenerationAbort abort,
  }) async {
    final body = jsonEncode(_body(request));
    final url = stream ? streamUrl : generateUrl;
    for (var attempt = 1; ; attempt++) {
      SeiseiException failure;
      var retryable = false;
      Duration? retryAfter;
      try {
        abort.throwIfAborted();
        final httpRequest =
            http.AbortableRequest('POST', url, abortTrigger: abort.trigger)
              ..headers.addAll({
                'content-type': 'application/json',
                'accept': stream ? 'text/event-stream' : 'application/json',
                'x-goog-api-key': _apiKey,
                ...headers,
              })
              ..body = body;
        final response = await abort.guard(_client.send(httpRequest));
        final status = response.statusCode;
        if (status >= 200 && status < 300) return response;
        final errorBody = await abort.guard(response.stream.bytesToString());
        failure = _httpError(status, errorBody, response.headers);
        retryable = _retryableStatuses.contains(status);
        if (failure is RateLimitedException) retryAfter = failure.retryAfter;
      } on SeiseiException {
        if (abort.isAborted) throw abort.exception;
        rethrow;
      } on Object catch (error) {
        if (abort.isAborted) throw abort.exception;
        failure = _unreachable(error);
        retryable = true;
      }
      final delay = retryable
          ? retry?.delayAfter(attempt, retryAfter: retryAfter)
          : null;
      if (delay == null) throw failure;
      await abort.guard(Future<void>.delayed(delay));
    }
  }

  static const _retryableStatuses = {408, 429, 500, 502, 503, 504};

  Map<String, Object?> _body<T>(GenerationRequest<T> request) {
    final extra = switch (request.metadata[requestOptionsMetadataKey]) {
      final Map<Object?, Object?> map => _stringKeyed(map),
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
      if (extra['generationConfig'] case final Map<Object?, Object?> config)
        ..._stringKeyed(config),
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
        return [_text(message.text ?? '')];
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
            final Map<Object?, Object?> args => _stringKeyed(args),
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
      'MAX_TOKENS' => FinishReason.length,
      _ => FinishReason.other,
    };
    if (message.text == null && message.toolCalls.isNotEmpty) {
      return GenerationResponse<T>.toolCalls(
        toolCalls: message.toolCalls,
        providerId: id,
        finishReason: finishReason ?? FinishReason.toolCalls,
        usage: usage,
        rawValue: message,
        metadata: metadata,
      );
    }
    return GenerationResponse<T>(
      value: _decodeValue(request, message, finishReason),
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

  T _decodeValue<T>(
    GenerationRequest<T> request,
    GeminiMessage message,
    FinishReason? finishReason,
  ) {
    try {
      final schema = request.schema;
      if (schema == null) return request.decode(message.text);
      final Object? parsed;
      try {
        parsed = jsonDecode(message.text ?? '');
      } on FormatException catch (error) {
        throw SeiseiException(
          SeiseiErrorCode.decodeFailed,
          'The ${schema.name ?? 'structured'} response is not valid JSON: '
          '${error.message}',
          source: message.text,
        );
      }
      schema.checkOutput(parsed);
      return request.decode(parsed);
    } on SeiseiException catch (error) {
      if (finishReason == FinishReason.length &&
          error.code == SeiseiErrorCode.decodeFailed) {
        throw SeiseiException(
          SeiseiErrorCode.truncated,
          'The reply hit the output token limit before it was complete: '
          '${error.message}',
          source: error,
        );
      }
      rethrow;
    } on Object catch (error) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The response decoder failed: $error',
        source: error,
      );
    }
  }

  T? _tryDecode<T>(GenerationRequest<T> request, Object? snapshot) {
    try {
      return request.decode(snapshot);
    } on Object {
      return null;
    }
  }

  SeiseiException _httpError(
    int status,
    String body,
    Map<String, String> headers,
  ) {
    Object? error;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) error = decoded['error'];
    } on FormatException {
      error = null;
    }
    final header = int.tryParse(headers['retry-after']?.trim() ?? '');
    return _apiError(
      error,
      status: status,
      retryAfter: header == null ? null : Duration(seconds: header),
    );
  }

  /// Maps a Google API `error` object, from an HTTP error body or a stream
  /// event, to a [SeiseiException].
  SeiseiException _apiError(
    Object? error, {
    required int? status,
    Duration? retryAfter,
  }) {
    final map = error is Map ? error : const <Object?, Object?>{};
    final code = status ?? (map['code'] as num?)?.toInt();
    final grpcStatus = map['status'] as String?;
    final detail = map['message'] as String?;
    final details = [
      if (map['details'] case final List<Object?> list)
        ...list.whereType<Map<Object?, Object?>>(),
    ];
    final reasons = {for (final d in details) ?d['reason'] as String?};
    final message =
        'The Gemini API returned '
        '${code == null ? 'an error' : 'HTTP $code'}'
        '${grpcStatus == null ? '' : ' ($grpcStatus)'}'
        '${detail == null ? '.' : ': $detail'}';
    if (code == 429 || grpcStatus == 'RESOURCE_EXHAUSTED') {
      return RateLimitedException(
        message,
        retryAfter: retryAfter ?? _retryDelay(details),
        source: error,
      );
    }
    final seiseiCode = switch ((code, grpcStatus)) {
      (401 || 403, _) || (_, 'UNAUTHENTICATED' || 'PERMISSION_DENIED') =>
        SeiseiErrorCode.unauthorized,
      _ when reasons.contains('API_KEY_INVALID') =>
        SeiseiErrorCode.unauthorized,
      (408 || 504, _) || (_, 'DEADLINE_EXCEEDED') => SeiseiErrorCode.timeout,
      _ => SeiseiErrorCode.providerUnavailable,
    };
    return SeiseiException(seiseiCode, message, source: error);
  }

  /// Reads `retryDelay` (such as `"37s"`) from a `google.rpc.RetryInfo`
  /// error detail.
  static Duration? _retryDelay(List<Map<Object?, Object?>> details) {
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

  SeiseiException _unreachable(Object error) {
    return SeiseiException(
      SeiseiErrorCode.providerUnavailable,
      'Could not reach the Gemini API at $generateUrl.',
      source: error,
    );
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
    if (response['usageMetadata'] case final Map<Object?, Object?> u) {
      usage = _stringKeyed(u);
    }
    if (response['promptFeedback'] case final Map<Object?, Object?> f) {
      blockReason = f['blockReason'] as String? ?? blockReason;
    }
    final candidate = switch (response['candidates']) {
      [final Map<Object?, Object?> first, ...] => first,
      _ => null,
    };
    if (candidate == null) return '';
    finishReason = candidate['finishReason'] as String? ?? finishReason;
    final content = candidate['content'];
    final incoming = content is Map ? content['parts'] : null;
    if (incoming is! List) return '';
    final text = StringBuffer();
    for (final part in incoming.whereType<Map<Object?, Object?>>()) {
      final next = _stringKeyed(part);
      final value = next['text'];
      final isThought = next['thought'] == true;
      if (value is String && !isThought) text.write(value);
      final last = parts.isEmpty ? null : parts.last;
      // Join adjacent text deltas of the same kind, keeping any signature.
      if (value is String &&
          last != null &&
          last['text'] is String &&
          (last['thought'] == true) == isThought &&
          !last.containsKey('thoughtSignature')) {
        last['text'] = '${last['text']}$value';
        if (next['thoughtSignature'] case final Object signature) {
          last['thoughtSignature'] = signature;
        }
      } else {
        parts.add(next);
      }
    }
    return text.toString();
  }
}

/// Splits a `text/event-stream` body into the `data` of each event.
///
/// Transport errors are passed to [onError] and the result is thrown.
Stream<String> _serverSentData(
  Stream<List<int>> bytes, {
  required SeiseiException Function(Object error) onError,
}) async* {
  final data = <String>[];
  final lines = bytes
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .handleError(
        (Object error) => throw onError(error),
        test: (error) => error is! SeiseiException,
      );
  await for (final line in lines) {
    if (line.isEmpty) {
      if (data.isNotEmpty) {
        yield data.join('\n');
        data.clear();
      }
      continue;
    }
    if (line.startsWith('data:')) {
      final value = line.substring(5);
      data.add(value.startsWith(' ') ? value.substring(1) : value);
    }
  }
  if (data.isNotEmpty) yield data.join('\n');
}

Object? _decodeJson(String source) {
  try {
    return jsonDecode(source);
  } on FormatException catch (error) {
    throw SeiseiException(
      SeiseiErrorCode.decodeFailed,
      'The Gemini API returned invalid JSON: ${error.message}',
      source: source,
    );
  }
}

Object? _emptySnapshotFor(Object? snapshot) {
  return switch (snapshot) {
    Map<Object?, Object?> _ => const <Object?, Object?>{},
    List<Object?> _ => const <Object?>[],
    _ => null,
  };
}

Map<String, Object?> _stringKeyed(Map<Object?, Object?> value) {
  return value.map((key, mapValue) => MapEntry('$key', mapValue));
}
