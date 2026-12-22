import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_http/seisei_http.dart';
import 'package:seisei_openai/src/api_error.dart';
import 'package:seisei_openai/src/completion.dart';
import 'package:seisei_openai/src/json_schema.dart';

/// Seisei provider for OpenAI-compatible chat completions endpoints.
///
/// One provider covers OpenAI, Azure OpenAI, OpenRouter, Ollama, LM Studio,
/// and any other server that implements `POST {baseUrl}/chat/completions`.
///
/// By default requests count as leaving the device: the provider does not
/// report [ModelCapability.onDeviceInference] and only serves requests whose
/// [GenerationRequest.privacyPolicy] is [PrivacyPolicy.cloudAllowed]. Set
/// `runsOnDevice` for a server on the same device.
final class OpenAiCompatibleProvider implements SeiseiProvider {
  /// Creates a provider.
  ///
  /// [baseUrl] defaults to the OpenAI API. Point it at another server, for
  /// example `http://localhost:11434/v1` for Ollama. [apiKey] is sent as a
  /// bearer token; servers that authenticate differently, such as Azure
  /// OpenAI's `api-key`, can use [headers] instead. [queryParameters] are
  /// added to every request URL, for example Azure's `api-version`.
  /// [outputLimitField] overrides the name `maxOutputTokens` is sent under.
  ///
  /// [capabilities] lists what the configured model supports. It defaults to
  /// [defaultCapabilities]; remove any the model or server lacks so routing
  /// can skip this provider.
  ///
  /// Set [runsOnDevice] only when the server runs on the same device as the
  /// app, for example an inference server on `localhost` or inside the app.
  /// The provider then reports [ModelCapability.onDeviceInference] and
  /// serves every [PrivacyPolicy]. This is the app's claim: the library
  /// cannot verify where the server runs. Debug builds assert that
  /// [baseUrl] is a loopback address when it is set. Without it,
  /// [ModelCapability.onDeviceInference] is removed from [capabilities].
  OpenAiCompatibleProvider({
    required this.model,
    Uri? baseUrl,
    this.apiKey,
    this.headers = const {},
    this.queryParameters = const {},
    this.id = 'openai_compatible',
    this.strictSchemas = true,
    this.runsOnDevice = false,
    this.headersProvider,
    RetryPolicy? retry,
    this.streamUsage = true,
    this.outputLimitField,
    Set<ModelCapability>? capabilities,
    http.Client? httpClient,
  }) : assert(
         !runsOnDevice || isLoopback(baseUrl ?? defaultBaseUrl),
         'runsOnDevice is set but the base URL is not a loopback address.',
       ),
       baseUrl = baseUrl ?? defaultBaseUrl,
       capabilities = Set.unmodifiable({
         ...(capabilities ?? defaultCapabilities).difference({
           ModelCapability.onDeviceInference,
         }),
         if (runsOnDevice) ModelCapability.onDeviceInference,
       }),
       _http = ModelHttpClient(
         service: 'the OpenAI-compatible server',
         retry: retry,
         httpClient: httpClient,
       );

  /// Whether [url] points at this device: `localhost`, `127.0.0.0/8` or
  /// `::1`.
  static bool isLoopback(Uri url) {
    final host = url.host.toLowerCase();
    return host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == '::1' ||
        host == '[::1]' ||
        RegExp(r'^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$').hasMatch(host);
  }

  /// The OpenAI API base URL.
  static final Uri defaultBaseUrl = Uri.parse('https://api.openai.com/v1');

  /// Capabilities reported when none are configured.
  static final Set<ModelCapability> defaultCapabilities = Set.unmodifiable({
    ModelCapability.structuredGeneration,
    ModelCapability.streaming,
    ModelCapability.toolCalling,
    ModelCapability.multiTurn,
    ModelCapability.stopSequences,
    ModelCapability.seed,
    ModelCapability.imageInput,
  });

  /// Metadata key for extra request body fields that Seisei has no typed
  /// option for. They are merged into the body before Seisei's own fields.
  ///
  /// Use [GenerationRequest.options] for temperature, the output limit, stop
  /// sequences and the seed.
  static const requestOptionsMetadataKey = 'seisei.openai.requestOptions';

  /// [GenerationResponse.metadata] key for the finish reason.
  static const finishReasonMetadataKey = 'seisei.openai.finishReason';

  /// [GenerationResponse.metadata] key for reported token usage.
  static const usageMetadataKey = 'seisei.openai.usage';

  @override
  final String id;

  /// Model name sent with every request.
  final String model;

  /// Base URL that `chat/completions` is resolved against.
  final Uri baseUrl;

  /// Bearer token, if the server needs one.
  final String? apiKey;

  /// Extra headers sent with every request.
  final Map<String, String> headers;

  /// Returns headers for each request, such as a short-lived token from
  /// your backend: `{'authorization': 'Bearer $token'}`.
  ///
  /// It runs before every attempt, after [apiKey] and [headers] are applied,
  /// so its values win. An error it throws fails the request with
  /// [SeiseiErrorCode.unauthorized].
  ///
  /// An API key compiled into a client app can be extracted from the binary.
  /// In apps, prefer a backend proxy, or this callback with a token your
  /// backend issues, over [apiKey].
  final FutureOr<Map<String, String>> Function()? headersProvider;

  /// Retries for rate limits and transient server errors, or `null` to fail
  /// on the first error.
  RetryPolicy? get retry => _http.retry;

  /// Whether streams ask for token usage (`stream_options.include_usage`),
  /// reported on the final chunk.
  ///
  /// Turn this off for servers that reject `stream_options`.
  final bool streamUsage;

  /// The body field [GenerationOptions.maxOutputTokens] is sent as.
  ///
  /// When it is `null`, that is `max_completion_tokens` for the OpenAI API
  /// and Azure's `/openai/v1` API, whose newer models take nothing else, and
  /// `max_tokens` for every other server. Set it to `max_completion_tokens`
  /// for a reasoning model behind an Azure deployment URL.
  final String? outputLimitField;

  /// Extra query parameters added to every request URL.
  final Map<String, String> queryParameters;

  /// Whether the app declared that the server runs on this device.
  ///
  /// See the constructor for what this changes.
  final bool runsOnDevice;

  /// Whether response schemas use OpenAI strict mode.
  ///
  /// Turn this off for servers that reject `strict: true`.
  final bool strictSchemas;

  /// Capabilities of the configured model.
  final Set<ModelCapability> capabilities;

  final ModelHttpClient _http;

  /// The chat completions URL requests are sent to.
  Uri get chatCompletionsUrl {
    final path = baseUrl.path.endsWith('/')
        ? '${baseUrl.path}chat/completions'
        : '${baseUrl.path}/chat/completions';
    return baseUrl.replace(
      path: path,
      queryParameters: {...baseUrl.queryParameters, ...queryParameters},
    );
  }

  /// Closes the HTTP client if this provider created it.
  void close() => _http.close();

  /// Reports configuration readiness without contacting the server.
  ///
  /// Network and authentication failures surface from [generate] and
  /// [stream] as [SeiseiErrorCode.network] and
  /// [SeiseiErrorCode.unauthorized].
  @override
  Future<ProviderAvailability> availability() async {
    if (model.trim().isEmpty) {
      return const ProviderAvailability.unavailable(
        'No model is configured for the OpenAI-compatible provider.',
      );
    }
    if (!baseUrl.hasScheme || baseUrl.host.isEmpty) {
      return ProviderAvailability.unavailable(
        'The OpenAI-compatible base URL "$baseUrl" is not absolute.',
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
    final JsonMap json;
    try {
      json = await _http.post(
        chatCompletionsUrl,
        body: _body(request, stream: false),
        headers: _headers,
        abort: abort,
        onFailure: _httpError,
      );
    } finally {
      abort.close();
    }
    return _response(request, _parseCompletion(json));
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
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
    final reply = ReplyStream(request, providerId: id);
    final refusal = StringBuffer();
    final toolCalls = SplayTreeMap<int, _ToolCallBuilder>();
    var finished = false;
    String? finishReason;
    String? responseModel;
    var usage = const <String, Object?>{};

    await for (final event in _http.postForEvents(
      chatCompletionsUrl,
      body: _body(request, stream: true),
      headers: _headers,
      abort: abort,
      onFailure: _httpError,
      onDone: () => finished = true,
    )) {
      _throwIfError(event);
      responseModel = _string(event['model']) ?? responseModel;
      if (event['usage'] case final JsonMap reported) usage = reported;
      final choice = _firstChoice(event);
      if (choice == null) continue;
      finishReason = _string(choice['finish_reason']) ?? finishReason;
      final delta = choice['delta'];
      if (delta is! JsonMap) continue;
      if (delta['refusal'] case final String text) refusal.write(text);
      if (delta['tool_calls'] case final List<Object?> deltas) {
        for (final call in deltas.whereType<JsonMap>()) {
          final index = call['index'] as int? ?? toolCalls.length;
          toolCalls.putIfAbsent(index, _ToolCallBuilder.new).add(call);
        }
      }
      final text = _content(delta['content']);
      if (text != null && text.isNotEmpty) {
        yield reply.add(text, rawValue: event);
      }
    }

    if (!finished && finishReason == null) {
      throw const SeiseiException(
        SeiseiErrorCode.network,
        'The OpenAI-compatible server ended the stream before the reply was '
        'complete.',
      );
    }

    yield GenerationChunk<T>.done(
      _response(
        request,
        OpenAiCompletion(
          content: reply.text,
          toolCalls: [
            for (final call in toolCalls.values) call.build(finishReason),
          ],
          finishReason: finishReason,
          model: responseModel,
          usage: usage,
          refusal: refusal.isEmpty ? null : refusal.toString(),
        ),
      ),
    );
  }

  GenerationResponse<T> _response<T>(
    GenerationRequest<T> request,
    OpenAiCompletion completion,
  ) {
    _throwIfRefused(completion);
    final finishReason = _finishReason(completion.finishReason);
    final usage = _usage(completion.usage);
    final metadata = {
      finishReasonMetadataKey: ?completion.finishReason,
      if (completion.usage.isNotEmpty) usageMetadataKey: completion.usage,
    };
    return request.buildResponse(
      text: completion.content,
      toolCalls: completion.toolCalls,
      providerId: id,
      finishReason: finishReason,
      usage: usage,
      rawValue: completion,
      metadata: metadata,
    );
  }

  static FinishReason? _finishReason(String? reason) {
    return switch (reason) {
      null => null,
      'stop' => FinishReason.stop,
      'length' => FinishReason.length,
      'tool_calls' || 'function_call' => FinishReason.toolCalls,
      'content_filter' => FinishReason.contentFilter,
      _ => FinishReason.other,
    };
  }

  GenerationUsage? _usage(Map<String, Object?> usage) {
    if (usage.isEmpty) return null;
    return GenerationUsage(
      inputTokens: (usage['prompt_tokens'] as num?)?.toInt(),
      outputTokens: (usage['completion_tokens'] as num?)?.toInt(),
    );
  }

  void _throwIfRefused(OpenAiCompletion completion) {
    final refusal = completion.refusal;
    if (refusal != null) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'The model refused: $refusal',
        source: completion,
      );
    }
    if (completion.finishReason == 'content_filter' &&
        (completion.content ?? '').isEmpty &&
        completion.toolCalls.isEmpty) {
      throw SeiseiException(
        SeiseiErrorCode.refused,
        'The reply was blocked by the content filter.',
        source: completion,
      );
    }
  }

  Future<Map<String, String>> _headers() async => {
    if (apiKey?.trim() case final key? when key.isNotEmpty)
      'authorization': 'Bearer $key',
    ...headers,
    ...?await headersProvider?.call(),
  };

  /// OpenAI's newer models only take `max_completion_tokens`; most other
  /// servers, and Azure's dated API versions, only know `max_tokens`.
  String get _outputLimitField {
    if (outputLimitField case final field?) return field;
    final host = baseUrl.host;
    final isOpenAi =
        host == 'api.openai.com' || host.endsWith('.api.openai.com');
    final isAzureV1 =
        host.endsWith('.azure.com') && baseUrl.path.startsWith('/openai/v1');
    return isOpenAi || isAzureV1 ? 'max_completion_tokens' : 'max_tokens';
  }

  Map<String, Object?> _body<T>(
    GenerationRequest<T> request, {
    required bool stream,
  }) {
    final schema = request.schema;
    final instructions = request.instructions;
    final extra = request.metadata[requestOptionsMetadataKey] as JsonMap?;
    final options = request.options;
    return {
      ...?extra,
      'model': model,
      'messages': [
        if (instructions != null) {'role': 'system', 'content': instructions},
        for (final message in request.messages) _message(message),
      ],
      'temperature': ?options.temperature,
      _outputLimitField: ?options.maxOutputTokens,
      if (options.stopSequences.isNotEmpty) 'stop': options.stopSequences,
      'seed': ?options.seed,
      if (schema != null)
        'response_format': OpenAiJsonSchemaEncoder(
          strict: strictSchemas,
        ).encodeResponseFormat(schema),
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {
              'type': 'function',
              'function': {
                'name': tool.name,
                'description': tool.description,
                'parameters': tool.parameters.isEmpty
                    ? const {
                        'type': 'object',
                        'properties': <String, Object?>{},
                      }
                    : tool.parameters,
              },
            },
        ],
      'stream': stream,
      if (stream && streamUsage) 'stream_options': {'include_usage': true},
    };
  }

  Map<String, Object?> _message(GenerationMessage message) {
    return switch (message.role) {
      GenerationRole.system => {'role': 'system', 'content': message.text},
      GenerationRole.user when message.images.isNotEmpty => {
        'role': 'user',
        'content': [
          for (final image in message.images)
            {
              'type': 'image_url',
              'image_url': {'url': image.dataUrl},
            },
          if (message.text case final String text when text.isNotEmpty)
            {'type': 'text', 'text': text},
        ],
      },
      GenerationRole.user => {'role': 'user', 'content': message.text},
      GenerationRole.assistant => {
        'role': 'assistant',
        'content': message.text,
        if (message.toolCalls.isNotEmpty)
          'tool_calls': [
            for (final call in message.toolCalls)
              {
                'id': call.id,
                'type': 'function',
                'function': {
                  'name': call.name,
                  'arguments': jsonEncode(call.arguments),
                },
              },
          ],
      },
      GenerationRole.tool => {
        'role': 'tool',
        'tool_call_id': message.toolResult!.callId,
        'content': message.toolResult!.contentText,
      },
    };
  }

  OpenAiCompletion _parseCompletion(JsonMap body) {
    _throwIfError(body);
    final choice = _firstChoice(body);
    final message = choice?['message'];
    if (message is! JsonMap) {
      throw SeiseiException(
        SeiseiErrorCode.decodeFailed,
        'The chat completion response has no message.',
        source: body,
      );
    }
    final finishReason = _string(choice?['finish_reason']);
    return OpenAiCompletion(
      content: _content(message['content']),
      refusal: switch (message['refusal']) {
        final String refusal when refusal.isNotEmpty => refusal,
        _ => null,
      },
      toolCalls: [
        if (message['tool_calls'] case final List<Object?> calls)
          for (final call in calls.whereType<JsonMap>())
            (_ToolCallBuilder()..add(call)).build(finishReason),
      ],
      finishReason: finishReason,
      model: _string(body['model']),
      usage: switch (body['usage']) {
        final JsonMap usage => usage,
        _ => const {},
      },
      raw: body,
    );
  }

  static String? _string(Object? value) => value is String ? value : null;

  /// The text of a message's `content`, which some servers, such as Mistral
  /// with reasoning on, send as a list of typed parts.
  static String? _content(Object? content) => switch (content) {
    final String text => text,
    final List<Object?> parts => [
      for (final part in parts)
        if (part case {'type': 'text', 'text': final String text}) text,
    ].join(),
    _ => null,
  };

  static JsonMap? _firstChoice(JsonMap body) => switch (body['choices']) {
    [final JsonMap choice, ...] => choice,
    _ => null,
  };

  /// Some servers report an error in the body of a 200 reply or in a stream
  /// event.
  static void _throwIfError(JsonMap body) {
    final error = switch (body['error']) {
      null => null,
      final JsonMap error => error,
      final message => {'message': '$message'},
    };
    if (error == null) return;
    throw openAiException(
      error,
      service: 'The OpenAI-compatible server',
      // OpenRouter puts the upstream HTTP status in the code.
      failure: switch (error['code']) {
        final int status when status >= 400 => HttpFailure(status),
        _ => null,
      },
      raw: body,
    );
  }

  static SeiseiException _httpError(HttpFailure failure) => openAiException(
    failure.error,
    service: 'The OpenAI-compatible server',
    failure: failure,
  );
}

/// Assembles a [ToolCall] from a full message entry or streamed deltas.
final class _ToolCallBuilder {
  static final _random = Random();

  String? _id;
  final _name = StringBuffer();
  final _arguments = StringBuffer();

  void add(JsonMap delta) {
    _id = delta['id'] as String? ?? _id;
    final function = delta['function'];
    if (function is JsonMap) {
      if (function['name'] case final String name) {
        _name.write(name);
      }
      if (function['arguments'] case final String arguments) {
        _arguments.write(arguments);
      }
    }
  }

  ToolCall build(String? finishReason) {
    final name = _name.toString();
    return ToolCall(
      // Some servers leave the id out; results are matched by it.
      id: switch (_id) {
        final id? when id.isNotEmpty => id,
        _ =>
          'call_${_random.nextInt(1 << 30).toRadixString(16)}'
              '${_random.nextInt(1 << 30).toRadixString(16)}',
      },
      name: name,
      arguments: parseToolArguments(
        name,
        _arguments.toString(),
        finishReason: OpenAiCompatibleProvider._finishReason(finishReason),
      ),
    );
  }
}
