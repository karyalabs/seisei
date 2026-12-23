import 'dart:async';

import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';

/// One scripted reply of a [ScriptedProvider].
final class ScriptedReply {
  /// A reply whose raw value is decoded through the request's decoder.
  ///
  /// When streamed, each of [deltas] is emitted as a text chunk before the
  /// final chunk. [usage] is reported with the reply.
  const ScriptedReply.value(this.rawValue, {this.deltas = const [], this.usage})
    : toolCalls = const [],
      error = null,
      hangs = false;

  /// A reply in which the model only calls tools.
  const ScriptedReply.toolCalls(this.toolCalls, {this.usage})
    : rawValue = null,
      deltas = const [],
      error = null,
      hangs = false;

  /// A reply that fails with [error].
  ///
  /// When streamed, [deltas] are emitted first, so the failure can happen
  /// before or after the first chunk.
  const ScriptedReply.error(
    SeiseiException this.error, {
    this.deltas = const [],
  }) : rawValue = null,
       toolCalls = const [],
       usage = null,
       hangs = false;

  /// A reply that never arrives, until the request's timeout or
  /// cancellation ends it.
  ///
  /// When streamed, [deltas] are emitted first.
  const ScriptedReply.hang({this.deltas = const []})
    : rawValue = null,
      toolCalls = const [],
      usage = null,
      error = null,
      hangs = true;

  /// Raw value passed to the request's decoder.
  final Object? rawValue;

  /// Text chunks emitted before the final chunk or the error.
  final List<String> deltas;

  /// Tool calls the model makes.
  final List<ToolCall> toolCalls;

  /// Token usage the reply reports.
  final GenerationUsage? usage;

  /// Failure to throw.
  final SeiseiException? error;

  /// Whether the reply never arrives.
  final bool hangs;
}

/// Provider that answers each request with the next [ScriptedReply] and
/// records every request it receives.
///
/// Use it to test multi-step flows such as `SeiseiClient.run` and
/// router fallback while streaming. It honours
/// [GenerationRequest.timeout] and [GenerationRequest.cancellation] like a
/// real provider, so [ScriptedReply.hang] can test both.
///
/// Like a real provider it refuses a request while it is not [available],
/// when a capability is missing, or, for a scripted cloud provider, when the
/// privacy policy keeps the request on the device. A refused request uses up
/// no reply.
final class ScriptedProvider implements SeiseiProvider {
  /// Creates a provider that replies with [replies] in order.
  ///
  /// By default it is an on-device model that streams, calls tools and
  /// writes structured output. To script a cloud model, pass [capabilities]
  /// without [ModelCapability.onDeviceInference].
  ScriptedProvider({
    required this.id,
    required List<ScriptedReply> replies,
    Set<ModelCapability>? capabilities,
    this.available = true,
  }) : capabilities =
           capabilities ??
           {
             ModelCapability.structuredGeneration,
             ModelCapability.streaming,
             ModelCapability.toolCalling,
             ModelCapability.multiTurn,
             ModelCapability.onDeviceInference,
           },
       _replies = List.of(replies);

  @override
  final String id;

  /// Capabilities this provider reports.
  final Set<ModelCapability> capabilities;

  /// Whether this provider is available.
  final bool available;

  final List<ScriptedReply> _replies;

  /// Every request received, oldest first.
  final List<GenerationRequest<Object?>> requests = [];

  @override
  Future<ProviderAvailability> availability() async {
    if (!available) {
      return const ProviderAvailability.unavailable('Scripted unavailable.');
    }
    return ProviderAvailability.available(capabilities: capabilities);
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    final reply = await _next(request);
    if (reply.error case final error?) throw error;
    if (reply.hangs) await _hang(request);
    if (reply.toolCalls.isNotEmpty) {
      return GenerationResponse<T>.toolCalls(
        toolCalls: reply.toolCalls,
        providerId: id,
        usage: reply.usage,
      );
    }
    return GenerationResponse<T>(
      value: request.decodeValue(reply.rawValue),
      providerId: id,
      usage: reply.usage,
      rawValue: reply.rawValue,
    );
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    final reply = await _next(request, streaming: true);
    for (final delta in reply.deltas) {
      yield GenerationChunk<T>(providerId: id, delta: delta, rawValue: delta);
    }
    if (reply.error case final error?) throw error;
    if (reply.hangs) await _hang(request);
    yield GenerationChunk<T>(
      providerId: id,
      value: reply.toolCalls.isEmpty
          ? request.decodeValue(reply.rawValue)
          : null,
      toolCalls: reply.toolCalls,
      finishReason: reply.toolCalls.isEmpty ? null : FinishReason.toolCalls,
      usage: reply.usage,
      rawValue: reply.rawValue,
      isDone: true,
    );
  }

  /// Waits until [request] times out or is cancelled, then throws.
  Future<Never> _hang<T>(GenerationRequest<T> request) async {
    final abort = GenerationAbort(
      timeout: request.timeout,
      cancellation: request.cancellation,
    );
    try {
      // Without a timeout or cancellation the reply never arrives.
      await (abort.trigger ?? Completer<void>().future);
      throw abort.exception;
    } finally {
      abort.close();
    }
  }

  Future<ScriptedReply> _next<T>(
    GenerationRequest<T> request, {
    bool streaming = false,
  }) async {
    GenerationAbort(cancellation: request.cancellation)
      ..throwIfAborted()
      ..close();
    requests.add(request);
    await checkCanServe(request, streaming: streaming);
    if (_replies.isEmpty) {
      throw StateError('ScriptedProvider "$id" has no replies left.');
    }
    return _replies.removeAt(0);
  }
}
