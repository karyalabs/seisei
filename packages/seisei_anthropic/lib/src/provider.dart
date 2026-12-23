import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_anthropic/src/json_schema.dart';
import 'package:seisei_anthropic/src/message.dart';
import 'package:seisei_http/seisei_http.dart';

/// Seisei provider for the Anthropic Messages API (`POST /v1/messages`).
///
/// It is a cloud provider: it never reports
/// [ModelCapability.onDeviceInference] and only serves requests whose
/// [GenerationRequest.privacyPolicy] is [PrivacyPolicy.cloudAllowed].
///
/// The API key is the app's to supply, for example the user's own key. The
/// provider sends it in the `x-api-key` header and never logs it or puts it
/// in an error message.
final class AnthropicProvider implements SeiseiProvider {
  /// Creates a provider for [model], such as `claude-sonnet-5-5`.
  ///
  /// [baseUrl] defaults to the Anthropic API; point it at a proxy that
  /// speaks the same API if you have one. [maxOutputTokens] is the
  /// `max_tokens` sent when the request's
  /// [GenerationOptions.maxOutputTokens] is not set; the API requires one.
  ///
  /// [capabilities] lists what the model supports. It defaults to
  /// [defaultCapabilities]. [ModelCapability.onDeviceInference] is always
  /// removed.
  AnthropicProvider({
    required this.model,
    required String apiKey,
    Uri? baseUrl,
    this.apiVersion = defaultApiVersion,
    this.maxOutputTokens = 16000,
    this.headers = const {},
    RetryPolicy? retry,
    this.id = 'anthropic',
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
         service: 'the Anthropic API',
         retry: retry,
         httpClient: httpClient,
       );

  /// The Anthropic API base URL.
  static final Uri defaultBaseUrl = Uri.parse('https://api.anthropic.com/v1');

  /// The `anthropic-version` header sent by default.
  ///
  /// This version rejects `temperature`, so the provider does not send
  /// [GenerationOptions.temperature].
  static const defaultApiVersion = '2026-10-21';

  /// Capabilities reported when none are configured.
  static final Set<ModelCapability> defaultCapabilities = Set.unmodifiable({
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.toolCalling,
    ModelCapability.multiTurn,
    ModelCapability.stopSequences,
    ModelCapability.imageInput,
  });

  /// [GenerationRequest.metadata] key for extra request body fields Seisei
  /// has no typed option for, such as `thinking` or
  /// `output_config: {'effort': 'low'}`. They are merged into the body
  /// before Seisei's own fields; `output_config` is merged key by key.
  static const requestOptionsMetadataKey = 'seisei.anthropic.requestOptions';

  /// [GenerationResponse.metadata] key for the stop reason.
  static const stopReasonMetadataKey = 'seisei.anthropic.stopReason';

  /// [GenerationResponse.metadata] key for reported token usage.
  static const usageMetadataKey = 'seisei.anthropic.usage';

  @override
  final String id;

  /// Model name sent with every request.
  final String model;

  /// Base URL that `messages` is resolved against.
  final Uri baseUrl;

  /// The `anthropic-version` header value.
  final String apiVersion;

  /// `max_tokens` used when the request does not set one.
  final int maxOutputTokens;

  /// Extra headers sent with every request, such as `anthropic-beta`.
  final Map<String, String> headers;

  /// Retries for rate limits and transient server errors, or `null` to fail
  /// on the first error.
  RetryPolicy? get retry => _http.retry;

  /// Capabilities of the configured model.
  final Set<ModelCapability> capabilities;

  final String _apiKey;
  final ModelHttpClient _http;

  /// Content of recent replies that called tools, keyed by the first tool
  /// call id, so a tool loop can send them back with their `thinking`
  /// blocks, which [GenerationMessage] does not carry.
  ///
  /// Thinking is signed together with everything sent before it, and the API
  /// rejects it after any other prefix, so each entry keeps the fingerprint
  /// of what was sent.
  final _replayed =
      <String, ({int prefix, List<Map<String, Object?>> content})>{};
  static const _replayLimit = 256;

  /// The Messages API URL requests are sent to.
  Uri get messagesUrl {
    final path = baseUrl.path.endsWith('/')
        ? '${baseUrl.path}messages'
        : '${baseUrl.path}/messages';
    return baseUrl.replace(path: path);
  }

  /// Closes the HTTP client if this provider created it.
  void close() => _http.close();

  /// Reports configuration readiness without contacting the API.
  @override
  Future<ProviderAvailability> availability() async {
    if (model.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No model is configured for the Anthropic provider.',
      );
    }
    if (_apiKey.isEmpty) {
      return const ProviderAvailability.unavailable(_noApiKey);
    }
    return ProviderAvailability.available(capabilities: capabilities);
  }

  static const _noApiKey =
      'No API key is configured for the Anthropic provider.';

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
    final prompt = _prompt(request);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    final JsonMap reply;
    try {
      reply = await _http.post(
        messagesUrl,
        body: _body(request, prompt, stream: false),
        headers: _headers,
        abort: abort,
        onFailure: _httpError,
      );
    } finally {
      abort.close();
    }
    if (reply['error'] case final JsonMap error) throw _replyError(error);
    final content = reply['content'];
    if (content is! List<Object?>) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The Anthropic reply has no content.',
        source: reply,
      );
    }
    return _response(
      request,
      prompt,
      _message(
        content: [...content.whereType<JsonMap>()],
        stopReason: reply['stop_reason'] as String?,
        model: reply['model'] as String?,
        usage: switch (reply['usage']) {
          final JsonMap usage => usage,
          _ => const {},
        },
        raw: reply,
      ),
    );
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
    final prompt = _prompt(request);
    final reply = ReplyStream(request, providerId: id);
    final blocks = SplayTreeMap<int, _BlockBuilder>();
    String? stopReason;
    String? responseModel;
    final usage = <String, Object?>{};

    await for (final event in _http.postForEvents(
      messagesUrl,
      body: _body(request, prompt, stream: true),
      headers: _headers,
      abort: abort,
      onFailure: _httpError,
    )) {
      switch (event['type']) {
        case 'error':
          throw _replyError(switch (event['error']) {
            final JsonMap error => error,
            _ => const {},
          });
        case 'message_start':
          if (event['message'] case final JsonMap message) {
            responseModel = message['model'] as String?;
            if (message['usage'] case final JsonMap start) usage.addAll(start);
          }
        case 'content_block_start':
          final index = event['index'] as int? ?? blocks.length;
          if (event['content_block'] case final JsonMap block) {
            blocks[index] = _BlockBuilder(block);
          }
        case 'content_block_delta':
          final builder = blocks[event['index'] as int? ?? -1];
          if (event['delta'] case final JsonMap delta) {
            final text = builder?.add(delta);
            if (text == null || text.isEmpty) continue;
            yield reply.add(text, rawValue: event);
          }
        case 'message_delta':
          if (event['delta'] case final JsonMap delta) {
            stopReason = delta['stop_reason'] as String? ?? stopReason;
          }
          if (event['usage'] case final JsonMap more) usage.addAll(more);
      }
    }
    if (stopReason == null) {
      throw const SeiseiException(
        SeiseiErrorCode.network,
        'The Anthropic API ended the stream before the reply was complete.',
      );
    }

    final built = [
      for (final builder in blocks.values)
        if (!_isDiscarded(stopReason) || !builder.isToolUse) builder,
    ];
    yield GenerationChunk<T>.done(
      _response(
        request,
        prompt,
        _message(
          content: [
            for (final builder in built)
              builder.build(_finishReason(stopReason)),
          ],
          argumentErrors: {
            for (final builder in built) builder.id: ?builder.argumentsError,
          },
          stopReason: stopReason,
          model: responseModel,
          usage: usage,
        ),
      ),
    );
  }

  Map<String, String> _headers() => {
    'anthropic-version': apiVersion,
    'x-api-key': _apiKey,
    ...headers,
  };

  Map<String, Object?> _body<T>(
    GenerationRequest<T> request,
    _Prompt prompt, {
    required bool stream,
  }) {
    final extra = switch (request.metadata[requestOptionsMetadataKey]) {
      final JsonMap map => map,
      _ => const <String, Object?>{},
    };
    final schema = request.schema;
    final options = request.options;
    final outputConfig = {
      if (extra['output_config'] case final JsonMap config) ...config,
      if (schema != null)
        'format': {
          'type': 'json_schema',
          'schema': encodeAnthropicSchema(schema),
        },
    };
    return {
      ...extra,
      'model': model,
      'max_tokens': options.maxOutputTokens ?? maxOutputTokens,
      'system': ?prompt.system,
      'messages': prompt.messages,
      if (options.stopSequences.isNotEmpty)
        'stop_sequences': options.stopSequences,
      if (outputConfig.isNotEmpty) 'output_config': outputConfig,
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {
              'name': tool.name,
              'description': tool.description,
              'input_schema': tool.parameters.isEmpty
                  ? const {
                      'type': 'object',
                      'properties': <String, Object?>{},
                    }
                  : tool.parameters,
            },
        ],
      'stream': stream,
    };
  }

  /// The system prompt and messages of [request].
  ///
  /// When any replayed reply was made after another prompt than the one it
  /// would follow now, for example because older turns were trimmed or the
  /// tools changed, no thinking is sent at all: the API takes a conversation
  /// with none, but not with a gap.
  _Prompt _prompt<T>(GenerationRequest<T> request) =>
      _promptWith(request, thinking: true) ??
      _promptWith(request, thinking: false)!;

  /// Maps Seisei messages to Anthropic turns. System messages go to the
  /// top-level `system` field; consecutive turns with the same role are
  /// merged, so parallel tool results share one user turn as the API
  /// expects.
  ///
  /// Returns `null` when [thinking] is set and a replayed reply does not
  /// follow exactly what was sent before it.
  _Prompt? _promptWith<T>(
    GenerationRequest<T> request, {
    required bool thinking,
  }) {
    final system = [
      ?request.instructions,
      for (final message in request.messages)
        if (message.role == GenerationRole.system) ?message.text,
    ];
    final extra = request.metadata[requestOptionsMetadataKey];
    var prefix = jsonEncode([
      if (extra is Map) ...[extra['system'], extra['tools']],
      system,
      for (final tool in request.tools)
        [tool.name, tool.description, tool.parameters],
    ]).hashCode;
    final turns = <({String role, List<Map<String, Object?>> content})>[];
    void add(String role, List<Map<String, Object?>> content) {
      if (content.isEmpty) return;
      prefix = Object.hash(prefix, role, jsonEncode(content));
      if (turns.isNotEmpty && turns.last.role == role) {
        turns.last.content.addAll(content);
      } else {
        turns.add((role: role, content: [...content]));
      }
    }

    for (final message in request.messages) {
      switch (message.role) {
        case GenerationRole.system:
          break;
        case GenerationRole.user:
          add('user', [
            for (final image in message.images) _image(image),
            if (message.images.isEmpty || (message.text ?? '').isNotEmpty)
              _text(message.text ?? ''),
          ]);
        case GenerationRole.assistant:
          final replayed = _replayed[message.toolCalls.firstOrNull?.id];
          if (thinking && replayed != null && replayed.prefix != prefix) {
            return null;
          }
          final replay = replayed?.content;
          add('assistant', [
            if (replay != null)
              for (final block in replay)
                if (thinking || !_isThinking(block)) block,
            if (replay == null) ...[
              if (message.text case final text? when text.isNotEmpty)
                _text(text),
              for (final call in message.toolCalls)
                {
                  'type': 'tool_use',
                  'id': call.id,
                  'name': call.name,
                  'input': call.arguments,
                },
            ],
          ]);
        case GenerationRole.tool:
          final result = message.toolResult!;
          add('user', [
            {
              'type': 'tool_result',
              'tool_use_id': result.callId,
              'content': result.contentText,
              if (result.isError) 'is_error': true,
            },
          ]);
      }
    }
    return (
      system: system.isEmpty ? null : system.join('\n\n'),
      messages: [
        for (final turn in turns) {'role': turn.role, 'content': turn.content},
      ],
      fingerprint: prefix,
    );
  }

  static bool _isThinking(Map<String, Object?> block) =>
      block['type'] == 'thinking' || block['type'] == 'redacted_thinking';

  static Map<String, Object?> _text(String text) => {
    'type': 'text',
    'text': text,
  };

  static Map<String, Object?> _image(GenerationImage image) => {
    'type': 'image',
    'source': switch (image.url) {
      final url? => {'type': 'url', 'url': url.toString()},
      null => {
        'type': 'base64',
        'media_type': image.mimeType,
        'data': image.base64Data,
      },
    },
  };

  AnthropicMessage _message({
    required List<Map<String, Object?>> content,
    required String? stopReason,
    required String? model,
    required Map<String, Object?> usage,
    Map<String, String> argumentErrors = const {},
    Object? raw,
  }) {
    final texts = [
      for (final block in content)
        if (block['type'] == 'text') block['text'] as String? ?? '',
    ];
    final toolCalls = [
      for (final block in content)
        if (block['type'] == 'tool_use')
          ToolCall(
            id: block['id'] as String? ?? '',
            name: block['name'] as String? ?? '',
            arguments: switch (block['input']) {
              final JsonMap input => input,
              _ => const {},
            },
            argumentsError: argumentErrors[block['id']],
          ),
    ];
    return AnthropicMessage(
      text: texts.isEmpty ? null : texts.join(),
      toolCalls: toolCalls,
      content: content,
      stopReason: stopReason,
      model: model,
      usage: usage,
      raw: raw,
    );
  }

  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    _Prompt prompt,
    AnthropicMessage message,
  ) {
    if (message.stopReason == 'refusal') {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'The model declined the request.',
        source: message,
      );
    }
    if (message.stopReason == 'schema_enforcement_failed') {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The model never wrote output that matches the schema.',
        source: message,
      );
    }
    final metadata = {
      stopReasonMetadataKey: ?message.stopReason,
      if (message.usage.isNotEmpty) usageMetadataKey: message.usage,
    };
    final response = request.buildResponse(
      text: message.text,
      toolCalls: message.toolCalls,
      providerId: id,
      finishReason: _finishReason(message.stopReason),
      usage: message.usage.isEmpty ? null : _usage(message.usage),
      rawValue: message,
      metadata: metadata,
    );
    if (message.toolCalls.isNotEmpty) {
      _replayed[message.toolCalls.first.id] = (
        prefix: prompt.fingerprint,
        content: message.content,
      );
      if (_replayed.length > _replayLimit) {
        _replayed.remove(_replayed.keys.first);
      }
    }
    return response;
  }

  static GenerationUsage _usage(JsonMap usage) {
    int? count(String key) => (usage[key] as num?)?.toInt();
    final uncached = count('input_tokens');
    return GenerationUsage(
      // `input_tokens` leaves out what the prompt cache wrote and read.
      inputTokens: uncached == null
          ? null
          : uncached +
                (count('cache_creation_input_tokens') ?? 0) +
                (count('cache_read_input_tokens') ?? 0),
      outputTokens: count('output_tokens'),
    );
  }

  /// Whether [stopReason] means the reply fails whatever it holds, so a
  /// tool call it was cut off in must not be parsed.
  static bool _isDiscarded(String? stopReason) =>
      stopReason == 'refusal' || stopReason == 'schema_enforcement_failed';

  static FinishReason? _finishReason(String? stopReason) =>
      switch (stopReason) {
        null => null,
        'end_turn' || 'stop_sequence' => FinishReason.stop,
        'max_tokens' || 'model_context_window_exceeded' => FinishReason.length,
        'tool_use' => FinishReason.toolCalls,
        _ => FinishReason.other,
      };

  /// Reads the reason from an error body.
  SeiseiException _httpError(HttpFailure failure) {
    final HttpFailure(:status, :error) = failure;
    final type = error['type']?.toString();
    final detail = error['message']?.toString();
    final isQuota = _isSpendLimit(error);
    return failure.toException(
      'The Anthropic API returned HTTP $status'
      '${type == null ? '' : ' ($type)'}'
      '${detail == null ? '.' : ': $detail'}',
      code: isQuota ? SeiseiErrorCode.rateLimited : _errorCode(type, detail),
      isQuota: isQuota,
      source: error.isEmpty ? null : error,
    );
  }

  /// Maps an [error] that came inside a stream or a 200 reply, without an
  /// HTTP status of its own.
  static SeiseiException _replyError(JsonMap error) {
    final type = error['type']?.toString();
    final detail = error['message']?.toString() ?? 'an unknown error';
    final isQuota = _isSpendLimit(error);
    return const HttpFailure(500).toException(
      'The Anthropic API stopped the reply'
      '${type == null ? '' : ' ($type)'}: $detail',
      code: isQuota ? SeiseiErrorCode.rateLimited : _errorCode(type, detail),
      isQuota: isQuota,
      source: error,
    );
  }

  /// Whether [error] says a spend limit is reached. Limits set by Anthropic
  /// or a contract have an error code; a limit set by the user has only its
  /// documented message.
  static bool _isSpendLimit(JsonMap error) {
    if (error['details'] case {
      'error_code':
          'enforced_spend_limit_reached' ||
          'contract_spend_limit_reached' ||
          'linked_organization_spend_limit_reached',
    }) {
      return true;
    }
    return RegExp(
      '^You have reached your specified (workspace )?API usage limits',
    ).hasMatch('${error['message']}');
  }

  /// The code for an API error `type`, or `null` when it adds nothing to
  /// the HTTP status.
  static SeiseiErrorCode? _errorCode(String? type, String? message) {
    return switch (type) {
      'invalid_request_error'
          when message != null && message.contains('prompt is too long') =>
        SeiseiErrorCode.contextLengthExceeded,
      'invalid_request_error' ||
      'not_found_error' ||
      'request_too_large' => SeiseiErrorCode.invalidRequest,
      'authentication_error' ||
      'permission_error' ||
      'billing_error' => SeiseiErrorCode.unauthorized,
      'rate_limit_error' => SeiseiErrorCode.rateLimited,
      'timeout_error' => SeiseiErrorCode.timeout,
      _ => null,
    };
  }
}

/// Assembles one content block from `content_block_start` and its deltas.
final class _BlockBuilder {
  _BlockBuilder(Map<String, Object?> start) : _block = {...start};

  final Map<String, Object?> _block;
  final _text = StringBuffer();
  final _json = StringBuffer();
  final _thinking = StringBuffer();
  final _signature = StringBuffer();

  bool get isToolUse => _block['type'] == 'tool_use';

  /// Applies [delta] and returns the reply text it adds, if any.
  String? add(JsonMap delta) {
    switch (delta['type']) {
      case 'text_delta':
        final text = delta['text'] as String? ?? '';
        _text.write(text);
        return text;
      case 'input_json_delta':
        _json.write(delta['partial_json'] as String? ?? '');
      case 'thinking_delta':
        _thinking.write(delta['thinking'] as String? ?? '');
      case 'signature_delta':
        _signature.write(delta['signature'] as String? ?? '');
    }
    return null;
  }

  /// The block's id, which only tool calls have.
  String get id => _block['id'] as String? ?? '';

  /// What was wrong with a tool call's arguments, once built.
  String? argumentsError;

  Map<String, Object?> build(FinishReason? finishReason) {
    switch (_block['type']) {
      case 'text':
        _block['text'] = '${_block['text'] ?? ''}$_text';
      case 'thinking':
        _block['thinking'] = '${_block['thinking'] ?? ''}$_thinking';
        if (_signature.isNotEmpty) _block['signature'] = '$_signature';
      case 'tool_use':
        final source = _json.toString();
        if (source.trim().isEmpty) break;
        final call = parseToolCall(
          id: id,
          name: '${_block['name']}',
          arguments: source,
          finishReason: finishReason,
        );
        _block['input'] = call.arguments;
        argumentsError = call.argumentsError;
    }
    return _block;
  }
}

/// What a request sends as its prompt, and a fingerprint of it that also
/// covers the tools.
typedef _Prompt = ({
  String? system,
  List<Map<String, Object?>> messages,
  int fingerprint,
});
