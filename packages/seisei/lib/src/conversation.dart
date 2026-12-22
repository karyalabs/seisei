import 'dart:async';
import 'dart:convert';

import 'package:kiso/kiso.dart';
import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/client.dart';
import 'package:seisei/src/message.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/run.dart';
import 'package:seisei/src/run_event.dart';
import 'package:seisei/src/tool.dart';

/// A chat with a model: the history, and a [Run] for each new turn.
///
/// [send] starts a run with the whole [history] plus the new user turn.
/// When the run finishes, the turn lands in [history] exactly as the model
/// saw it: the user message, each assistant message that called tools, the
/// tool results, and the final answer. A run that fails or is cancelled
/// leaves [history] as it was and keeps its user turn in [failed], so the
/// app can offer [retry].
///
/// ```dart
/// final chat = Conversation(client, instructions: 'Be brief.');
/// final run = chat.send('What is on my board?');
/// await for (final event in run.events) {
///   if (event case TextDelta(:final text)) stdout.write(text);
/// }
/// await run.result;
/// save(chat.toJson());
/// ```
///
/// One turn runs at a time: starting another while [isBusy] throws a
/// [StateError].
final class Conversation {
  /// Starts a conversation on [client], optionally from an earlier
  /// [history].
  ///
  /// [instructions], [tools], [approval], [maxSteps], [options] and
  /// [privacyPolicy] apply to every turn.
  ///
  /// With [maxMessages], each request carries at most that many history
  /// messages: the oldest whole turns are left out (never a tool call
  /// without its result), system messages in [history] are always kept, and
  /// the newest turn is sent whole even when it alone is longer. [history]
  /// itself keeps every message.
  Conversation(
    this.client, {
    this.instructions,
    List<GenerationMessage> history = const [],
    List<Tool<Object?, Object?>> tools = const [],
    this.approval = ApprovalPolicy.standard,
    this.maxSteps = 8,
    this.maxMessages,
    this.options = const GenerationOptions(),
    this.privacyPolicy = PrivacyPolicy.onDevicePreferred,
  }) : tools = List.unmodifiable(tools),
       _history = List.of(history) {
    if (maxMessages case final max? when max < 1) {
      throw ArgumentError.value(max, 'maxMessages', 'Must be at least 1.');
    }
  }

  /// Restores a conversation saved with [toJson].
  ///
  /// Only the history is saved; the other arguments are the app's and work
  /// as in the default constructor. Throws a [DecodeException] with a JSON
  /// Pointer to the bad value when [json] is not a valid
  /// `seisei.conversation` document, and with
  /// [ResultCode.unsupportedVersion] for a version this package cannot read.
  factory Conversation.fromJson(
    Map<String, Object?> json,
    SeiseiClient client, {
    String? instructions,
    List<Tool<Object?, Object?>> tools = const [],
    ApprovalPolicy approval = ApprovalPolicy.standard,
    int maxSteps = 8,
    int? maxMessages,
    GenerationOptions options = const GenerationOptions(),
    PrivacyPolicy privacyPolicy = PrivacyPolicy.onDevicePreferred,
  }) {
    return Conversation(
      client,
      instructions: instructions,
      history: _format.decode(json).body,
      tools: tools,
      approval: approval,
      maxSteps: maxSteps,
      maxMessages: maxMessages,
      options: options,
      privacyPolicy: privacyPolicy,
    );
  }

  /// Envelope format name written by [toJson].
  static const format = 'seisei.conversation';

  /// Envelope format version written by [toJson].
  static const version = 1;

  static final JsonFormat<List<GenerationMessage>> _format = JsonFormat(
    format,
    version: version,
    schema: const ObjectSchema(
      required: {'messages': ListSchema(ObjectSchema(allowUnknown: true))},
    ),
    decode: (body) {
      final messages = (body! as Map)['messages']! as List<Object?>;
      return [
        for (var i = 0; i < messages.length; i++)
          _under(
            '/messages/$i',
            () => GenerationMessage.fromJson((messages[i]! as Map).cast()),
          ),
      ];
    },
    encode: (messages) => {
      'messages': [for (final message in messages) message.toJson()],
    },
  );

  /// Client every turn runs on.
  final SeiseiClient client;

  /// System instructions sent with every turn.
  final String? instructions;

  /// Tools the model may call in every turn.
  final List<Tool<Object?, Object?>> tools;

  /// Which tool calls wait for `Run.decide`.
  final ApprovalPolicy approval;

  /// Most generations one turn may take while calling tools.
  final int maxSteps;

  /// Most history messages sent with a request, or `null` for all.
  final int? maxMessages;

  /// Sampling options for turns that do not set their own.
  final GenerationOptions options;

  /// Where turns may run, for the ones started with [send], [ask] or
  /// [retry]. A cloud provider needs [PrivacyPolicy.cloudAllowed], or a
  /// `SeiseiRouter` that allows cloud fallback. [sendRequest] uses the
  /// request's own policy.
  final PrivacyPolicy privacyPolicy;

  final List<GenerationMessage> _history;
  final _changes = StreamController<void>.broadcast();
  Run<Object?>? _active;
  List<GenerationMessage>? _pending;
  _Turn? _failed;
  _Turn? _last;

  /// Every finished turn, oldest message first.
  List<GenerationMessage> get history => List.unmodifiable(_history);

  /// Fires after [history], [pending] or [failed] changes, so a UI can
  /// rebuild. Broadcast; closes with [close].
  Stream<void> get changes => _changes.stream;

  /// The run of the turn in progress, or `null`.
  Run<Object?>? get activeRun => _active;

  /// Whether a turn is in progress.
  bool get isBusy => _active != null;

  /// Messages of the turn in progress, not yet in [history]. Empty when
  /// idle.
  List<GenerationMessage> get pending => List.unmodifiable(_pending ?? []);

  /// Messages of the last turn that failed or was cancelled, until the next
  /// turn starts or [undo] or [clear] drops it. [retry] sends it again.
  List<GenerationMessage>? get failed => _failed?.messages;

  /// Sends [text], and any [images] it refers to, as the next user turn and
  /// answers in text.
  Run<String> send(
    String text, {
    List<GenerationImage> images = const [],
    CancellationToken? cancellation,
  }) {
    return sendRequest(
      GenerationRequest.text(
        text,
        images: images,
        options: options,
        privacyPolicy: privacyPolicy,
        cancellation: cancellation,
      ),
    );
  }

  /// Sends [text] as the next user turn and asks for an answer that matches
  /// [schema], decoded with [fromJson]. The answer is kept in [history] as
  /// its JSON text.
  Run<T> ask<T>(
    String text, {
    required ObjectSchema schema,
    required T Function(Map<String, Object?> json) fromJson,
    List<GenerationImage> images = const [],
    CancellationToken? cancellation,
  }) {
    return sendRequest(
      GenerationRequest<T>.structured(
        prompt: text,
        schema: schema,
        fromJson: fromJson,
        images: images,
        options: options,
        privacyPolicy: privacyPolicy,
        cancellation: cancellation,
      ),
    );
  }

  /// Sends [request] as the next turn: its messages are the new turn and
  /// go after [history]. Use it for messages that are not plain text or for
  /// per-turn options, schemas or metadata.
  ///
  /// The request gets this conversation's [instructions] when it has none,
  /// and its tools are sent along with [tools].
  Run<T> sendRequest<T>(GenerationRequest<T> request) {
    if (isBusy) {
      throw StateError('A turn is already in progress.');
    }
    final turn = _Turn(
      request.messages,
      (messages) => _start<T>(request.copyWith(messages: messages)),
    );
    _last = null;
    final run = _start(request.copyWith(messages: _context(request.messages)));
    _track(turn, run);
    return run;
  }

  /// Sends a turn again: the [failed] one when there is one, otherwise the
  /// last turn in [history], which is dropped first.
  ///
  /// The run has the result type of the original turn (a `Run<String>`
  /// for [send] and for turns restored from JSON). Throws a [StateError]
  /// while [isBusy] or when there is no turn to retry.
  Run<Object?> retry() {
    if (isBusy) {
      throw StateError('A turn is already in progress.');
    }
    if (_failed case final failed?) return _rerun(failed);
    final start = _lastTurnStart();
    if (start < 0) {
      throw StateError('There is no turn to retry.');
    }
    final last = _last;
    final messages = _history.sublist(start);
    _history.removeRange(start, _history.length);
    final turn =
        last ??
        _Turn(
          [
            ...messages.takeWhile(
              (message) =>
                  message.role != GenerationRole.assistant &&
                  message.role != GenerationRole.tool,
            ),
          ],
          (messages) => _start<String>(
            GenerationRequest<String>.conversation(
              messages: messages,
              decode: GenerationRequest.decodeAsText,
              options: options,
              privacyPolicy: privacyPolicy,
            ),
          ),
        );
    return _rerun(turn);
  }

  /// Drops the last turn from [history] (or the [failed] one, when there is
  /// one) and returns its messages, so the app can put the text back in the
  /// composer. Returns an empty list when there is nothing to drop.
  ///
  /// Throws a [StateError] while [isBusy].
  List<GenerationMessage> undo() {
    if (isBusy) {
      throw StateError('Cannot undo while a turn is in progress.');
    }
    if (_failed case final failed?) {
      _failed = null;
      _notify();
      return failed.messages;
    }
    final start = _lastTurnStart();
    if (start < 0) return const [];
    final removed = _history.sublist(start);
    _history.removeRange(start, _history.length);
    _last = null;
    _notify();
    return removed;
  }

  /// Empties [history] and forgets the [failed] turn.
  ///
  /// Throws a [StateError] while [isBusy].
  void clear() {
    if (isBusy) {
      throw StateError('Cannot clear while a turn is in progress.');
    }
    _history.clear();
    _failed = null;
    _last = null;
    _notify();
  }

  /// [history] as a `seisei.conversation` envelope:
  ///
  /// ```json
  /// {"format": "seisei.conversation", "version": 1,
  ///  "body": {"messages": [{"role": "user", "text": "Hi"}]}}
  /// ```
  ///
  /// Only the history is saved; a turn in progress is not.
  Map<String, Object?> toJson() => _format.encode(_history);

  /// Cancels the turn in progress, if any, and closes [changes].
  Future<void> close() {
    _active?.cancel();
    return _changes.close();
  }

  Run<Object?> _rerun(_Turn turn) {
    final run = turn.start(_context(turn.messages));
    _track(turn, run);
    return run;
  }

  void _track(_Turn turn, Run<Object?> run) {
    _failed = null;
    _pending = turn.messages;
    _active = run;
    _notify();
    run.result
        .then(
          (_) {
            _history
              ..addAll(turn.messages)
              ..addAll(_answer(run.log));
            _last = turn;
            _settle();
          },
          onError: (Object _) {
            _failed = turn;
            _settle();
          },
        )
        .ignore();
  }

  Run<T> _start<T>(GenerationRequest<T> request) {
    return client.run(
      request.instructions == null && instructions != null
          ? request.copyWith(instructions: instructions)
          : request,
      tools: tools,
      approval: approval,
      maxSteps: maxSteps,
    );
  }

  void _settle() {
    _active = null;
    _pending = null;
    _notify();
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  int _lastTurnStart() =>
      _history.lastIndexWhere((m) => m.role == GenerationRole.user);

  /// History plus [turn], without the oldest whole turns past
  /// [maxMessages].
  List<GenerationMessage> _context(List<GenerationMessage> turn) {
    final all = [..._history, ...turn];
    final max = maxMessages;
    if (max == null || all.length <= max) return all;
    var start = _history.length;
    for (var i = 0; i < _history.length; i++) {
      if (_history[i].role == GenerationRole.user && all.length - i <= max) {
        start = i;
        break;
      }
    }
    return [
      for (final message in _history.take(start))
        if (message.role == GenerationRole.system) message,
      ...all.skip(start),
    ];
  }

  /// The messages a finished run adds after its user turn, built from its
  /// events the same way `Run` builds each follow-up request.
  static List<GenerationMessage> _answer(RunLog log) {
    final messages = <GenerationMessage>[];
    final text = StringBuffer();
    for (final event in log.events) {
      switch (event) {
        case TextDelta(text: final delta):
          text.write(delta);
        case StepFinished(:final toolCalls):
          if (toolCalls.isNotEmpty) {
            messages.add(
              GenerationMessage.assistant(
                text: text.isEmpty ? null : text.toString(),
                toolCalls: toolCalls,
              ),
            );
            text.clear();
          }
        case ToolFinished(:final result):
          messages.add(GenerationMessage.toolResult(result));
        case RunFinished(:final output):
          messages.add(
            GenerationMessage.assistant(
              text: switch (output) {
                final String value => value,
                null => text.toString(),
                _ => jsonEncode(output),
              },
            ),
          );
        default:
      }
    }
    return messages;
  }
}

/// A turn's messages and how to start a run for it.
final class _Turn {
  const _Turn(this.messages, this.start);

  final List<GenerationMessage> messages;
  final Run<Object?> Function(List<GenerationMessage> context) start;
}

/// Runs [decode], putting [path] in front of any [DecodeException] path.
T _under<T>(String path, T Function() decode) {
  try {
    return decode();
  } on DecodeException catch (error) {
    throw error.under(path);
  }
}
