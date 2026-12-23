import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_apple/seisei_apple.dart';

/// Backend that talks to the native Flutter plugin over a method channel.
///
/// Native failures surface as [AppleFoundationModelsBackendException]s, which
/// [AppleFoundationModelsProvider] maps onto `SeiseiException`s.
///
/// Streams share one event channel. Each stream has a request id, so
/// several can run at once and cancelling one leaves the others running,
/// across every backend on the same channels.
final class MethodChannelAppleFoundationModelsBackend
    implements AppleFoundationModelsBackend {
  /// Creates a method-channel Apple backend.
  MethodChannelAppleFoundationModelsBackend({
    MethodChannel? channel,
    EventChannel? streamChannel,
  }) : _channel = channel ?? defaultChannel,
       _streamChannel = streamChannel ?? defaultStreamChannel;

  /// Channel used by the native iOS and macOS plugin implementations.
  static const defaultChannel = MethodChannel('dev.jha.seisei/seisei_apple');

  /// Event channel the native plugin sends stream events on.
  static const defaultStreamChannel = EventChannel(
    'dev.jha.seisei/seisei_apple/stream',
  );

  final MethodChannel _channel;
  final EventChannel _streamChannel;
  late final _StreamHub _hub = _StreamHub.of(_channel, _streamChannel);

  @override
  Future<AppleFoundationModelsAvailability> availability() async {
    final Map<String, Object?>? result;
    try {
      result = await _channel.invokeMapMethod<String, Object?>('availability');
    } on MissingPluginException {
      return const AppleFoundationModelsAvailability(
        systemAvailable: false,
        reason: 'This platform has no native Apple bridge.',
      );
    }
    if (result == null) {
      return const AppleFoundationModelsAvailability(
        systemAvailable: false,
        reason: 'Native Apple bridge returned no availability result.',
      );
    }

    return AppleFoundationModelsAvailability(
      systemAvailable: result['systemAvailable'] == true,
      reason: result['reason'] as String?,
    );
  }

  @override
  Future<Object?> respond(AppleFoundationModelsRequest request) async {
    if (request.stream) {
      throw UnsupportedError(
        'Use stream() for native Apple streaming generation.',
      );
    }

    final requestId = _hub.nextRequestId();
    var finished = false;
    unawaited(
      request.abortTrigger?.then((_) async {
        if (!finished) await _hub.cancelNative(requestId);
      }),
    );
    try {
      return await _channel.invokeMethod<Object?>(
        'respond',
        _arguments(request, requestId),
      );
    } on PlatformException catch (error) {
      throw _backendException(error);
    } finally {
      finished = true;
    }
  }

  /// Streams native chunks. Cancelling the subscription, which the provider
  /// does on abort, stops the native task for this stream only.
  @override
  Stream<Object?> stream(AppleFoundationModelsRequest request) =>
      _hub.stream((requestId) => _arguments(request, requestId));

  @override
  Future<void> closeSession(String sessionId) async {
    try {
      await _channel.invokeMethod<void>('closeSession', {
        'sessionId': sessionId,
      });
    } on MissingPluginException {
      // An older plugin keeps no sessions, so there is nothing to close.
    }
  }

  Map<String, Object?> _arguments(
    AppleFoundationModelsRequest request,
    int requestId,
  ) {
    return {
      'requestId': requestId,
      'prompt': request.prompt,
      if (request.schema case final schema?) 'schema': jsonEncode(schema),
      'instructions': ?request.instructions,
      'temperature': ?request.temperature,
      'maximumResponseTokens': ?request.maximumResponseTokens,
      'sessionId': ?request.sessionId,
    };
  }
}

AppleFoundationModelsBackendException _backendException(
  PlatformException error,
) {
  return AppleFoundationModelsBackendException(
    code: error.code,
    message: error.message,
    details: error.details,
  );
}

/// The request ids and open streams of one pair of channels.
///
/// The native plugin keeps one table of requests and one event listener per
/// engine, so every backend on the same channels has to share this too.
final class _StreamHub {
  _StreamHub(this._channel, this._streamChannel);

  factory _StreamHub.of(MethodChannel channel, EventChannel streamChannel) =>
      _hubs.putIfAbsent(
        (channel.name, streamChannel.name),
        () => _StreamHub(channel, streamChannel),
      );

  static final _hubs = <(String, String), _StreamHub>{};

  final MethodChannel _channel;
  final EventChannel _streamChannel;
  int _nextRequestId = 0;

  /// Open streams by request id.
  final _streams = <int, StreamController<Object?>>{};

  /// The shared event channel subscription, open while any stream is.
  /// [_stopEventsIfIdle] cancels it once the last stream ends.
  // ignore: cancel_subscriptions, cancelled in _stopEventsIfIdle.
  StreamSubscription<Object?>? _events;

  int nextRequestId() => _nextRequestId++;

  Stream<Object?> stream(Map<String, Object?> Function(int id) arguments) {
    final requestId = nextRequestId();
    late final StreamController<Object?> controller;
    controller = StreamController<Object?>(
      onListen: () {
        _streams[requestId] = controller;
        // Listening before starting means no early event is missed: both
        // messages go to the platform in order.
        _events ??= _streamChannel.receiveBroadcastStream().listen(
          _onEvent,
          onError: _onChannelError,
        );
        unawaited(_start(requestId, arguments(requestId)));
      },
      onCancel: () async {
        if (_streams.remove(requestId) != null) {
          _stopEventsIfIdle();
          await cancelNative(requestId);
        }
      },
    );
    return controller.stream;
  }

  Future<void> _start(int requestId, Map<String, Object?> arguments) async {
    try {
      await _channel.invokeMethod<void>('startStream', arguments);
    } on PlatformException catch (error, stackTrace) {
      _finish(
        requestId,
        error: _backendException(error),
        stackTrace: stackTrace,
      );
    } on Object catch (error, stackTrace) {
      _finish(requestId, error: error, stackTrace: stackTrace);
    }
  }

  Future<void> cancelNative(int requestId) async {
    try {
      await _channel.invokeMethod<void>('cancel', {'requestId': requestId});
    } on Object {
      // Cancelling is best effort; an older plugin has no cancel method.
    }
  }

  void _onEvent(Object? event) {
    if (event is! Map) return;
    final requestId = (event['requestId'] as num?)?.toInt();
    final controller = _streams[requestId];
    if (requestId == null || controller == null) return;
    switch (event['type']) {
      case 'chunk':
        controller.add(event['value']);
      case 'done':
        controller.add(AppleFoundationModelsDone(event['value']));
        _finish(requestId);
      case 'error':
        _finish(
          requestId,
          error: AppleFoundationModelsBackendException(
            code: '${event['code'] ?? 'generation_failed'}',
            message: event['message'] as String?,
          ),
        );
      default:
        // An unknown event type means the plugin and this backend disagree
        // on the wire format, so the stream fails instead of hanging.
        _finish(
          requestId,
          error: DecodeException(
            'Unknown native stream event type "${event['type']}".',
            path: '/type',
            source: event,
          ),
        );
    }
  }

  /// The event channel itself failed, so every open stream ends with it.
  void _onChannelError(Object error, StackTrace stackTrace) {
    for (final requestId in _streams.keys.toList()) {
      _finish(requestId, error: error, stackTrace: stackTrace);
    }
  }

  void _finish(int requestId, {Object? error, StackTrace? stackTrace}) {
    final controller = _streams.remove(requestId);
    if (controller == null) return;
    if (error != null) controller.addError(error, stackTrace);
    unawaited(controller.close());
    _stopEventsIfIdle();
  }

  void _stopEventsIfIdle() {
    if (_streams.isNotEmpty) return;
    final events = _events;
    _events = null;
    unawaited(events?.cancel());
  }
}
