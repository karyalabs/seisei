import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:seisei/seisei.dart';
import 'package:seisei_android/seisei_android.dart';

/// [GeminiNanoBackend] that talks to the Android plugin over platform
/// channels.
///
/// Generation streams share one event channel and carry a request id, so
/// several can run at once and cancelling one stops only its native job,
/// across every backend on the same channels. Listeners to [download] share
/// one download. On any platform other than Android, [status] reports
/// [GeminiNanoStatus.unsupportedOs] and [download] fails with
/// `NOT_AVAILABLE`.
final class MethodChannelGeminiNanoBackend implements GeminiNanoBackend {
  /// Creates a platform-channel backend.
  MethodChannelGeminiNanoBackend({
    MethodChannel? channel,
    EventChannel? streamChannel,
    EventChannel? downloadChannel,
  }) : _channel = channel ?? defaultChannel,
       _streamChannel = streamChannel ?? defaultStreamChannel,
       _downloadChannel = downloadChannel ?? defaultDownloadChannel;

  /// Method channel of the Android plugin.
  static const defaultChannel = MethodChannel('dev.jha.seisei/seisei_android');

  /// Event channel the plugin sends generation stream events on.
  static const defaultStreamChannel = EventChannel(
    'dev.jha.seisei/seisei_android/stream',
  );

  /// Event channel the plugin sends download progress on.
  static const defaultDownloadChannel = EventChannel(
    'dev.jha.seisei/seisei_android/download',
  );

  final MethodChannel _channel;
  final EventChannel _streamChannel;
  final EventChannel _downloadChannel;
  late final _StreamHub _hub = _StreamHub.of(_channel, _streamChannel);

  /// The running download of each download channel.
  static final _downloads = <String, _Download>{};

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<GeminiNanoStatus> status(GeminiNanoConfig config) async {
    if (!_isAndroid) return GeminiNanoStatus.unsupportedOs;
    final String? name;
    try {
      name = await _channel.invokeMethod<String>('status', _config(config));
    } on MissingPluginException {
      return GeminiNanoStatus.unsupportedOs;
    } on PlatformException catch (error) {
      throw _exception(error);
    }
    return GeminiNanoStatus.values.asNameMap()[name] ??
        GeminiNanoStatus.notReady;
  }

  @override
  Stream<GeminiNanoDownloadEvent> download(GeminiNanoConfig config) {
    return Stream.multi((listener) {
      void fail(GeminiNanoException error) {
        listener.addError(error);
        unawaited(listener.close());
      }

      if (!_isAndroid) {
        fail(
          const GeminiNanoException(
            'NOT_AVAILABLE',
            'Gemini Nano runs on Android only.',
          ),
        );
        return;
      }
      final name = _downloadChannel.name;
      final download = _downloads[name] ??= _Download(
        _downloadChannel,
        config,
        onEnd: () => _downloads.remove(name),
      );
      if (!download.isFor(config)) {
        fail(
          const GeminiNanoException('BUSY', 'Another model is downloading.'),
        );
        return;
      }
      final events = download.events.listen(
        listener.add,
        onError: listener.addError,
        onDone: listener.close,
      );
      listener.onCancel = events.cancel;
    });
  }

  @override
  Future<void> warmup(GeminiNanoConfig config) async {
    try {
      await _channel.invokeMethod<void>('warmup', _config(config));
    } on PlatformException catch (error) {
      throw _exception(error);
    }
  }

  @override
  Future<GeminiNanoReply> generate(GeminiNanoRequest request) async {
    final requestId = _hub.nextRequestId();
    var finished = false;
    unawaited(
      request.abortTrigger?.then((_) async {
        if (!finished) await _hub.cancelNative(requestId);
      }),
    );
    try {
      final reply = await _channel.invokeMapMethod<String, Object?>(
        'generate',
        _arguments(request, requestId),
      );
      return GeminiNanoReply(
        '${reply?['text'] ?? ''}',
        finishReason: _finishReason(reply?['finishReason']),
      );
    } on PlatformException catch (error) {
      throw _exception(error);
    } finally {
      finished = true;
    }
  }

  @override
  Stream<GeminiNanoReply> stream(GeminiNanoRequest request) =>
      _hub.stream((requestId) => _arguments(request, requestId));

  Map<String, Object?> _arguments(GeminiNanoRequest request, int requestId) {
    return {
      ..._config(request.config),
      'requestId': requestId,
      'prompt': request.prompt,
      'topK': ?request.config.topK,
      'temperature': ?request.temperature,
      'seed': ?request.seed,
      'maxOutputTokens': ?request.maxOutputTokens,
    };
  }
}

Map<String, Object?> _config(GeminiNanoConfig config) {
  return {
    'preference': config.preference.name,
    'releaseStage': config.releaseStage.name,
  };
}

GeminiNanoException _exception(PlatformException error) =>
    GeminiNanoException(error.code, error.message);

FinishReason? _finishReason(Object? name) =>
    FinishReason.values.asNameMap()[name];

/// One native download, shared by everyone who listens for it. An event
/// channel serves one listener at a time.
final class _Download {
  _Download(EventChannel channel, this._target, {required this._onEnd}) {
    _native = channel
        .receiveBroadcastStream(_config(_target))
        .listen(_onEvent, onError: _onError, onDone: _end);
  }

  final GeminiNanoConfig _target;
  final void Function() _onEnd;
  late final StreamSubscription<Object?> _native;
  late final _events = StreamController<GeminiNanoDownloadEvent>.broadcast(
    onCancel: _end,
  );
  var _ended = false;

  Stream<GeminiNanoDownloadEvent> get events => _events.stream;

  /// Whether this downloads the model [config] selects.
  bool isFor(GeminiNanoConfig config) =>
      config.preference == _target.preference &&
      config.releaseStage == _target.releaseStage;

  void _onEvent(Object? event) {
    final map = event! as Map<Object?, Object?>;
    _events.add(
      GeminiNanoDownloadEvent(
        GeminiNanoDownloadPhase.values.byName(map['type']! as String),
        bytesDownloaded: (map['bytes'] as num?)?.toInt() ?? 0,
      ),
    );
  }

  /// A failed download is over, whatever failed.
  void _onError(Object error, StackTrace stackTrace) {
    _events.addError(
      error is PlatformException ? _exception(error) : error,
      stackTrace,
    );
    _end();
  }

  void _end() {
    if (_ended) return;
    _ended = true;
    _onEnd();
    unawaited(_native.cancel());
    unawaited(_events.close());
  }
}

/// The request ids and open streams of one pair of channels.
///
/// The native plugin keeps one table of jobs and one event listener per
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
  final _streams = <int, StreamController<GeminiNanoReply>>{};

  /// The shared stream subscription, open while any stream is.
  // ignore: cancel_subscriptions, cancelled in _stopEventsIfIdle.
  StreamSubscription<Object?>? _events;

  int nextRequestId() => _nextRequestId++;

  Stream<GeminiNanoReply> stream(
    Map<String, Object?> Function(int id) arguments,
  ) {
    final requestId = nextRequestId();
    late final StreamController<GeminiNanoReply> controller;
    controller = StreamController<GeminiNanoReply>(
      onListen: () {
        _streams[requestId] = controller;
        // Listen before starting so no early event is missed.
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
    } on Object catch (error, stackTrace) {
      _finish(
        requestId,
        error: error is PlatformException ? _exception(error) : error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> cancelNative(int requestId) async {
    try {
      await _channel.invokeMethod<void>('cancel', {'requestId': requestId});
    } on Object {
      // Cancelling is best effort.
    }
  }

  void _onEvent(Object? event) {
    if (event is! Map) return;
    final requestId = (event['requestId'] as num?)?.toInt();
    final controller = _streams[requestId];
    if (requestId == null || controller == null) return;
    switch (event['type']) {
      case 'chunk':
        controller.add(GeminiNanoReply('${event['text'] ?? ''}'));
      case 'done':
        controller.add(
          GeminiNanoReply(
            '',
            finishReason: _finishReason(event['finishReason']),
          ),
        );
        _finish(requestId);
      case 'error':
        _finish(
          requestId,
          error: GeminiNanoException(
            '${event['code'] ?? 'UNKNOWN'}',
            event['message'] as String?,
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
