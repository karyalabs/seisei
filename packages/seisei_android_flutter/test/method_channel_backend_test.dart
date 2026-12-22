import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' as flutter_test;
import 'package:seisei/seisei.dart';
import 'package:seisei_android_flutter/seisei_android_flutter.dart';
import 'package:test/test.dart';

const _request = GeminiNanoRequest(prompt: 'Hi', maxOutputTokens: 8);

void main() {
  final messenger = flutter_test.TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;

  // Backends on the same channels share request ids, so each test gets its
  // own channels.
  var tests = 0;
  late MethodChannel channel;
  late EventChannel streamChannel;
  late EventChannel downloadChannel;
  late List<MethodCall> calls;
  late flutter_test.MockStreamHandlerEventSink events;
  var listens = 0;

  setUp(() {
    tests++;
    channel = MethodChannel('test.seisei/android-$tests');
    streamChannel = EventChannel('test.seisei/android-$tests/stream');
    downloadChannel = EventChannel('test.seisei/android-$tests/download');
    calls = [];
    listens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'generate'
          ? {'text': 'Hel', 'finishReason': 'length'}
          : null;
    });
    for (final channel in [streamChannel, downloadChannel]) {
      messenger.setMockStreamHandler(
        channel,
        flutter_test.MockStreamHandler.inline(
          onListen: (_, sink) {
            listens++;
            events = sink;
          },
        ),
      );
    }
  });

  MethodChannelGeminiNanoBackend backend() => MethodChannelGeminiNanoBackend(
    channel: channel,
    streamChannel: streamChannel,
    downloadChannel: downloadChannel,
  );

  test('should send a request and read the reply', () async {
    final reply = await backend().generate(_request);

    expect(reply.text, 'Hel');
    expect(reply.finishReason, FinishReason.length);
    expect(calls.single.arguments, {
      'preference': 'full',
      'releaseStage': 'stable',
      'requestId': 0,
      'prompt': 'Hi',
      'maxOutputTokens': 8,
    });
  });

  test('should not mix up the streams of two backends', () async {
    final first = backend().stream(_request).toList();
    final second = backend().stream(_request).toList();
    await pumpEventQueue();
    expect(listens, 1);

    events
      ..success({'requestId': 1, 'type': 'chunk', 'text': 'b'})
      ..success({'requestId': 0, 'type': 'chunk', 'text': 'a'})
      ..success({'requestId': 1, 'type': 'done', 'finishReason': 'stop'})
      ..success({'requestId': 0, 'type': 'done', 'finishReason': 'length'});

    expect(
      [for (final piece in await first) (piece.text, piece.finishReason)],
      [('a', null), ('', FinishReason.length)],
    );
    expect(
      [for (final piece in await second) (piece.text, piece.finishReason)],
      [('b', null), ('', FinishReason.stop)],
    );
  });

  test('should share one download and end it after an error', () async {
    const config = GeminiNanoConfig();
    final phases = <GeminiNanoDownloadPhase>[];
    final first = backend()
        .download(config)
        .forEach((event) => phases.add(event.phase));
    final second = backend().download(config).toList();
    final other = backend().download(
      const GeminiNanoConfig(preference: GeminiNanoPreference.fast),
    );
    final failed = Future.wait([
      for (final download in [first, second])
        expectLater(download, _throwsCode('NOT_ENOUGH_DISK_SPACE')),
      expectLater(other.toList(), _throwsCode('BUSY')),
    ]);
    await pumpEventQueue();
    expect(listens, 1);

    events
      ..success({'type': 'started'})
      ..error(code: 'NOT_ENOUGH_DISK_SPACE');
    await failed;
    expect(phases, [GeminiNanoDownloadPhase.started]);

    final again = backend().download(config).toList();
    await pumpEventQueue();
    expect(listens, 2);
    events
      ..success({'type': 'completed'})
      ..endOfStream();
    expect((await again).single.phase, GeminiNanoDownloadPhase.completed);
  });

  test('should fail a download off Android', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    await expectLater(
      backend().download(const GeminiNanoConfig()).toList(),
      _throwsCode('NOT_AVAILABLE'),
    );
  });
}

Matcher _throwsCode(String code) =>
    throwsA(isA<GeminiNanoException>().having((e) => e.code, 'code', code));
