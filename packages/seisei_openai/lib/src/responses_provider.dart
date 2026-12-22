import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_http/seisei_http.dart';
import 'package:seisei_openai/src/api_error.dart';
import 'package:seisei_openai/src/json_schema.dart';

/// Seisei provider for the OpenAI Responses API (`POST {baseUrl}/responses`).
///
/// It always streams over the wire and, by default, sends `store: false`, so
/// OpenAI keeps no copy of the conversation. Both are what Sign in with
/// ChatGPT requires, which makes this the provider for a person's ChatGPT
/// plan as well as for an API key: give it a [headersProvider] that returns
/// a fresh bearer token, as `package:seisei_chatgpt` does.
///
/// Requests leave the device, so it serves only
/// [PrivacyPolicy.cloudAllowed].
final class OpenAiResponsesProvider implements SeiseiProvider {
  /// Creates a provider for [model].
  ///
  /// [apiKey] is sent as a bearer token. [headersProvider] runs before every
  /// attempt and its headers win, so it can supply a short-lived token
  /// instead. [capabilities] defaults to [defaultCapabilities]. Set
  /// [usesChatGptPlan] when the token bills a person's ChatGPT plan.
  OpenAiResponsesProvider({
    required this.model,
    Uri? baseUrl,
    this.apiKey,
    this.headers = const {},
    this.headersProvider,
    this.id = 'openai_responses',
    this.store = false,
    this.strictSchemas = true,
    this.usesChatGptPlan = false,
    RetryPolicy? retry,
    Set<ModelCapability>? capabilities,
    http.Client? httpClient,
  }) : baseUrl = baseUrl ?? defaultBaseUrl,
       capabilities = Set.unmodifiable(
         (capabilities ?? defaultCapabilities).difference({
           ModelCapability.onDeviceInference,
         }),
       ),
       _http = ModelHttpClient(
         service: 'the OpenAI Responses API',
         retry: retry,
         httpClient: httpClient,
       );

  /// The OpenAI API base URL.
  static final Uri defaultBaseUrl = Uri.parse('https://api.openai.com/v1');

  /// Capabilities reported when none are configured.
  ///
  /// The Responses API has no stop sequences or seed.
  static final Set<ModelCapability> defaultCapabilities = Set.unmodifiable({
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.toolCalling,
    ModelCapability.multiTurn,
    ModelCapability.imageInput,
  });

  /// Error code OpenAI sends when the app has used up the share of the
  /// person's ChatGPT plan that they allowed it.
  ///
  /// It arrives as a [RateLimitedException] with
  /// [RateLimitedException.isQuota] set, whose `source` is an
  /// [OpenAiApiError] with this code. The person raises the limit in
  /// ChatGPT's settings, under Usage.
  static const String planUsageLimitCode = planUsageLimitErrorCode;

  /// Error code OpenAI sends when the person's ChatGPT plan cannot be used
  /// by apps right now, for example on a plan without app sharing.
  static const planUsageUnavailableCode =
      'subscription_sharing_usage_unavailable';

  /// [GenerationResponse.metadata] key for the response's `status`.
  static const statusMetadataKey = 'seisei.openai.status';

  @override
  final String id;

  /// Model sent with every request, such as a slug from `GET /models`.
  final String model;

  /// Base URL that `responses` is resolved against.
  final Uri baseUrl;

  /// Bearer token, if any.
  final String? apiKey;

  /// Extra headers sent with every request.
  final Map<String, String> headers;

  /// Returns headers for each attempt, such as
  /// `{'authorization': 'Bearer $token'}` with a token refreshed when it is
  /// about to expire.
  ///
  /// An error it throws fails the request with
  /// [SeiseiErrorCode.unauthorized].
  final FutureOr<Map<String, String>> Function()? headersProvider;

  /// Whether OpenAI may store responses. Sign in with ChatGPT requires
  /// `false`, the default.
  final bool store;

  /// Whether response schemas use strict mode.
  final bool strictSchemas;

  /// Whether requests are billed to a person's ChatGPT plan, which takes
  /// fewer options than an API key.
  ///
  /// When set, [GenerationOptions.temperature] and
  /// [GenerationOptions.maxOutputTokens] are not sent, since OpenAI rejects
  /// requests that have them, and system messages are sent with the
  /// `developer` role. `ChatGptAccount.provider` sets this.
  final bool usesChatGptPlan;

  /// Retries for rate limits and transient server errors, or `null` to fail
  /// on the first error. The plan usage limit is never retried.
  RetryPolicy? get retry => _http.retry;

  /// Capabilities of the configured model.
  final Set<ModelCapability> capabilities;

  final ModelHttpClient _http;

  /// Output items of recent replies that called tools, keyed by the first
  /// tool call id. Sending them back lets the model go on from its reasoning
  /// and keeps the `phase` of its messages, which [GenerationMessage] does
  /// not carry. OpenAI ignores reasoning that no longer fits the
  /// conversation or the model.
  final _replayed = <String, List<JsonMap>>{};
  static const _replayLimit = 256;

  /// The URL requests are sent to.
  Uri get responsesUrl {
    final path = baseUrl.path.endsWith('/')
        ? '${baseUrl.path}responses'
        : '${baseUrl.path}/responses';
    return baseUrl.replace(path: path);
  }

  /// Closes the HTTP client if this provider created it.
  void close() => _http.close();

  /// Reports configuration readiness without contacting the server.
  @override
  Future<ProviderAvailability> availability() async {
    if (model.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No model is configured for the OpenAI Responses provider.',
      );
    }
    return ProviderAvailability.available(capabilities: capabilities);
  }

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
      final reply = _ResponseBuilder(structured: request.schema != null);
      await for (final event in _events(request, abort)) {
        reply.add(event);
        if (reply.isDone) break;
      }
      return _response(request, reply.build());
    } finally {
      abort.close();
    }
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await checkCanServe(request, streaming: true);
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      final chunks = ReplyStream(request, providerId: id);
      final reply = _ResponseBuilder(structured: request.schema != null);
      await for (final event in _events(request, abort)) {
        final delta = reply.add(event);
        if (delta.isNotEmpty) yield chunks.add(delta, rawValue: event);
        if (reply.isDone) break;
      }
      yield GenerationChunk<T>.done(_response(request, reply.build()));
    } finally {
      abort.close();
    }
  }

  Stream<JsonMap> _events<T>(
    GenerationRequest<T> request,
    GenerationAbort abort,
  ) {
    return _http.postForEvents(
      responsesUrl,
      body: requestBody(request),
      headers: () async => {
        if (apiKey?.trim() case final key? when key.isNotEmpty)
          'authorization': 'Bearer $key',
        ...headers,
        ...?await headersProvider?.call(),
      },
      abort: abort,
      onFailure: (failure) => openAiException(
        failure.error,
        service: 'The OpenAI Responses API',
        failure: failure,
      ),
    );
  }

  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    OpenAiResponse reply,
  ) {
    final finishReason = switch (reply.incompleteReason) {
      'max_output_tokens' => FinishReason.length,
      'content_filter' => FinishReason.contentFilter,
      null when reply.toolCalls.isNotEmpty => FinishReason.toolCalls,
      null => FinishReason.stop,
      _ => FinishReason.other,
    };
    if (finishReason == FinishReason.contentFilter && reply.text == null) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'The reply was blocked by the content filter.',
        source: reply,
      );
    }
    final usage = reply.usage.isEmpty
        ? null
        : GenerationUsage(
            inputTokens: (reply.usage['input_tokens'] as num?)?.toInt(),
            outputTokens: (reply.usage['output_tokens'] as num?)?.toInt(),
          );
    final response = request.buildResponse(
      text: reply.text,
      toolCalls: reply.toolCalls,
      providerId: id,
      finishReason: finishReason,
      usage: usage,
      rawValue: reply,
      metadata: {statusMetadataKey: reply.status},
    );
    // Reasoning can only go back encrypted, as OpenAI may not have stored it.
    final replay = [
      for (final item in reply.output)
        if (item['type'] != 'reasoning' || item['encrypted_content'] is String)
          item,
    ];
    if (reply.toolCalls.isNotEmpty &&
        replay.any((i) => i['type'] == 'reasoning' || i['phase'] != null)) {
      _replayed[reply.toolCalls.first.id] = replay;
      if (_replayed.length > _replayLimit) {
        _replayed.remove(_replayed.keys.first);
      }
    }
    return response;
  }

  /// The JSON body sent for [request].
  Map<String, Object?> requestBody<T>(GenerationRequest<T> request) {
    final schema = request.schema;
    final options = request.options;
    return {
      'model': model,
      'instructions': ?request.instructions,
      'input': [for (final message in request.messages) ..._input(message)],
      'store': store,
      'stream': true,
      if (!usesChatGptPlan) ...{
        'temperature': ?options.temperature,
        'max_output_tokens': ?options.maxOutputTokens,
      },
      if (schema != null)
        'text': {
          'format': {
            'type': 'json_schema',
            'name': OpenAiJsonSchemaEncoder.responseFormatName(
              schema.name ?? '',
            ),
            'strict': strictSchemas,
            'schema': OpenAiJsonSchemaEncoder(
              strict: strictSchemas,
            ).encodeSchema(schema),
          },
        },
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {
              'type': 'function',
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.parameters.isEmpty
                  ? const {'type': 'object', 'properties': <String, Object?>{}}
                  : tool.parameters,
              'strict': false,
            },
        ],
    };
  }

  List<Map<String, Object?>> _input(GenerationMessage message) {
    return switch (message.role) {
      GenerationRole.system => [
        {
          'role': usesChatGptPlan ? 'developer' : 'system',
          'content': message.text,
        },
      ],
      GenerationRole.user when message.images.isNotEmpty => [
        {
          'role': 'user',
          'content': [
            for (final image in message.images)
              {'type': 'input_image', 'image_url': image.dataUrl},
            if (message.text case final String text when text.isNotEmpty)
              {'type': 'input_text', 'text': text},
          ],
        },
      ],
      GenerationRole.user => [
        {'role': 'user', 'content': message.text},
      ],
      GenerationRole.assistant
          when _replayed.containsKey(message.toolCalls.firstOrNull?.id) =>
        _replayed[message.toolCalls.first.id]!,
      GenerationRole.assistant => [
        if (message.text case final String text when text.isNotEmpty)
          {'role': 'assistant', 'content': text},
        for (final call in message.toolCalls)
          {
            'type': 'function_call',
            'call_id': call.id,
            'name': call.name,
            'arguments': jsonEncode(call.arguments),
          },
      ],
      GenerationRole.tool => [
        {
          'type': 'function_call_output',
          'call_id': message.toolResult!.callId,
          'output': message.toolResult!.contentText,
        },
      ],
    };
  }
}

/// A finished Responses API reply: the final chunk's `rawValue`.
final class OpenAiResponse {
  /// Creates a reply.
  const OpenAiResponse({
    required this.status,
    this.text,
    this.toolCalls = const [],
    this.output = const [],
    this.incompleteReason,
    this.usage = const {},
  });

  /// `completed` or `incomplete`.
  final String status;

  /// The output text, if the model wrote any.
  final String? text;

  /// The functions the model called.
  final List<ToolCall> toolCalls;

  /// The finished output items as sent, reasoning included, in order.
  final List<JsonMap> output;

  /// Why the response is incomplete, such as `max_output_tokens`.
  final String? incompleteReason;

  /// Token usage as reported.
  final Map<String, Object?> usage;
}

/// Assembles a reply from the events of one response.
final class _ResponseBuilder {
  _ResponseBuilder({required this.structured});

  /// Whether the reply is one JSON value. Commentary the model writes on the
  /// way to it is then left out of the text, which it would break.
  final bool structured;

  final _commentary = <Object?>{};
  final _text = StringBuffer();
  final _refusal = StringBuffer();
  final _calls = <String, _CallBuilder>{};
  final _output = <JsonMap>[];
  String? _status;
  String? _incompleteReason;
  JsonMap _usage = const {};

  /// Whether the response has completed; later events add nothing.
  bool get isDone => _status != null;

  /// Applies [event] and returns the reply text it adds, if any.
  String add(JsonMap event) {
    switch (event['type']) {
      case 'response.output_text.delta':
        if (_commentary.contains(event['item_id'])) break;
        final delta = event['delta'] as String? ?? '';
        _text.write(delta);
        return delta;
      case 'response.refusal.delta':
        _refusal.write(event['delta'] as String? ?? '');
      case 'response.output_item.added' || 'response.output_item.done':
        if (event['item'] case final JsonMap item) {
          if (event['type'] == 'response.output_item.done') _output.add(item);
          if (structured && item['phase'] == 'commentary') {
            _commentary.add(item['id']);
          }
          if (item['type'] == 'function_call') {
            _call(item['id'] ?? item['call_id']).update(item);
          }
        }
      case 'response.function_call_arguments.delta':
        _call(event['item_id']).arguments.write(event['delta'] ?? '');
      case 'response.completed' || 'response.incomplete':
        final response = event['response'];
        if (response is! JsonMap) {
          _status = 'completed';
          break;
        }
        _status = response['status'] as String? ?? 'completed';
        if (response['usage'] case final JsonMap usage) _usage = usage;
        if (response['incomplete_details'] case final JsonMap details) {
          _incompleteReason = details['reason'] as String?;
        }
      case 'response.failed':
        throw _failure(switch (event['response']) {
          {'error': final JsonMap error} => error,
          _ => const {},
        }, event);
      case 'error':
        // OpenAI documents the fields on the event itself, but also sends
        // them nested as in an HTTP error.
        throw _failure(switch (event['error']) {
          final JsonMap error => error,
          _ => {...event}..remove('type'),
        }, event);
    }
    return '';
  }

  /// The finished reply. Fails when the stream ended early or the model
  /// refused.
  OpenAiResponse build() {
    final status = _status;
    if (status == null) {
      throw const SeiseiException(
        SeiseiErrorCode.network,
        'The OpenAI Responses API ended the stream before the response '
        'completed.',
      );
    }
    if (_refusal.isNotEmpty) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'The model refused: $_refusal',
      );
    }
    return OpenAiResponse(
      status: status,
      text: _text.isEmpty ? null : _text.toString(),
      toolCalls: [
        // The filter can stop a call halfway, so none of them is used.
        if (_incompleteReason != 'content_filter')
          for (final call in _calls.values)
            call.build(
              _incompleteReason == 'max_output_tokens'
                  ? FinishReason.length
                  : null,
            ),
      ],
      output: _output,
      incompleteReason: _incompleteReason,
      usage: _usage,
    );
  }

  _CallBuilder _call(Object? id) => _calls.putIfAbsent('$id', _CallBuilder.new);

  static SeiseiException _failure(JsonMap error, JsonMap event) =>
      openAiException(error, service: 'The OpenAI Responses API', raw: event);
}

final class _CallBuilder {
  String? _callId;
  String? _name;
  String? _finalArguments;
  final arguments = StringBuffer();

  void update(JsonMap item) {
    _callId = item['call_id'] as String? ?? _callId;
    _name = item['name'] as String? ?? _name;
    if (item['arguments'] case final String value when value.isNotEmpty) {
      _finalArguments = value;
    }
  }

  ToolCall build(FinishReason? finishReason) {
    final name = _name ?? '';
    return ToolCall(
      id: _callId ?? '',
      name: name,
      arguments: parseToolArguments(
        name,
        _finalArguments ?? '$arguments',
        finishReason: finishReason,
      ),
    );
  }
}
