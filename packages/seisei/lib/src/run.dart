import 'dart:async';

import 'package:meta/meta.dart';
import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/message.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';
import 'package:seisei/src/run_event.dart';
import 'package:seisei/src/tool.dart';

/// The app's answer to an [ApprovalNeeded] event.
@immutable
final class ApprovalDecision {
  /// Lets the call run.
  const ApprovalDecision.approve() : approved = true, reason = null;

  /// Refuses the call. The model is told it was denied, with [reason] when
  /// given, and may carry on without it.
  const ApprovalDecision.deny({this.reason}) : approved = false;

  /// Whether the call may run.
  final bool approved;

  /// Why the call was denied, sent to the model.
  final String? reason;
}

/// Decides, from a tool's [Effect], whether a call runs straight away, waits
/// for the app's [ApprovalDecision], or is denied without asking.
@immutable
final class ApprovalPolicy {
  /// Asks before tools whose effect is in [ask], denies tools whose effect
  /// is in [deny], and runs the rest.
  const ApprovalPolicy({this.ask = const {}, this.deny = const {}});

  /// Asks before tools with an effect in [effects] and runs the rest.
  const ApprovalPolicy.askFor(Set<Effect> effects) : this(ask: effects);

  /// Runs every tool without asking. Use it only for trusted tools.
  static const allowAll = ApprovalPolicy();

  /// Runs read tools and asks before anything that writes or leaves the
  /// device. The default for [Run].
  static const standard = ApprovalPolicy.askFor({
    Effect.write,
    Effect.external,
  });

  /// Effects that wait for the app's decision.
  final Set<Effect> ask;

  /// Effects that are denied without asking. Wins over [ask].
  final Set<Effect> deny;
}

/// One model task with tools, from the first request to the final answer.
///
/// A run starts as soon as it is created and reports everything it does as
/// [events]. Calls that need approval wait until the app calls [decide].
/// The creator owns the run: call [cancel] when its result is no longer
/// wanted.
///
/// ```dart
/// final run = client.run(request, tools: [addTile]);
/// await for (final event in run.events) {
///   switch (event) {
///     case TextDelta(:final text):
///       transcript.write(text);
///     case ApprovalNeeded(:final call):
///       run.decide(call.id, await confirm(call));
///     case RunFinished():
///       break;
///     default:
///   }
/// }
/// final value = await run.result;
/// ```
final class Run<T> {
  /// Starts a run of [request] with [tools] on [_provider]. Most apps call
  /// `SeiseiClient.run` instead.
  ///
  /// Each tool call is checked against [approval] first. A run that is still
  /// calling tools after [maxSteps] generations fails with
  /// [SeiseiErrorCode.toolStepLimitExceeded]. [request] must not carry tool
  /// definitions of its own, since the run could not answer calls to them.
  Run({
    required this._provider,
    required GenerationRequest<T> request,
    List<Tool<Object?, Object?>> tools = const [],
    ApprovalPolicy approval = ApprovalPolicy.standard,
    int maxSteps = 8,
  }) : _policy = approval,
       _maxSteps = maxSteps,
       _tools = {for (final tool in tools) tool.name: tool} {
    if (maxSteps < 1) {
      throw ArgumentError.value(maxSteps, 'maxSteps', 'Must be at least 1.');
    }
    if (_tools.length != tools.length) {
      throw ArgumentError.value(
        [for (final tool in tools) tool.name],
        'tools',
        'Tool names must be unique.',
      );
    }
    if (request.tools.isNotEmpty) {
      throw ArgumentError.value(
        [for (final tool in request.tools) tool.name],
        'request.tools',
        'Pass tools with handlers as `tools:` instead.',
      );
    }
    if (request.cancellation case final outer?) {
      if (outer.isCancelled) _cancellation.cancel();
      unawaited(outer.whenCancelled.then((_) => cancel()));
    }
    _request = request.copyWith(
      tools: [for (final tool in tools) tool.definition],
      cancellation: _cancellation,
    );
    // The run reports failure through events and [result]; an app that only
    // listens to events must not see an unhandled error.
    _result.future.ignore();
    unawaited(_drive());
  }

  final SeiseiProvider _provider;
  final ApprovalPolicy _policy;
  final int _maxSteps;
  final Map<String, Tool<Object?, Object?>> _tools;
  late GenerationRequest<T> _request;

  final _cancellation = CancellationToken();
  late final _abort = GenerationAbort(cancellation: _cancellation);
  final _result = Completer<T>();
  final _events = <RunEvent>[];
  final _pending =
      <String, ({ToolCall call, Completer<ApprovalDecision> decision})>{};
  var _changed = Completer<void>();

  /// Every event so far, then each new one until the run ends.
  ///
  /// Each listener gets the whole run from its first event, so listening
  /// late loses nothing. The stream closes after [RunFinished] or
  /// [RunFailed].
  Stream<RunEvent> get events async* {
    var index = 0;
    while (true) {
      while (index < _events.length) {
        yield _events[index++];
      }
      if (isDone) return;
      await _changed.future;
    }
  }

  /// The decoded final answer. Fails with a [SeiseiException] when the run
  /// fails or is cancelled.
  Future<T> get result => _result.future;

  /// Whether the run has finished or failed.
  bool get isDone => _result.isCompleted;

  /// The run so far, ready to save as JSON or replay in a test.
  RunLog get log => RunLog(List.of(_events));

  /// Calls waiting for [decide], oldest first.
  List<ToolCall> get pendingApprovals =>
      List.unmodifiable([for (final waiting in _pending.values) waiting.call]);

  /// Answers the [ApprovalNeeded] event for [callId].
  ///
  /// Returns whether the call was still waiting. It no longer is when the
  /// run was cancelled while the user was deciding.
  bool decide(String callId, ApprovalDecision decision) {
    final pending = _pending.remove(callId);
    if (pending == null) return false;
    pending.decision.complete(decision);
    return true;
  }

  /// Stops the run. It fails with [SeiseiErrorCode.cancelled], and no tool
  /// starts after this. Does nothing once the run is done.
  ///
  /// A tool handler that is already running cannot be interrupted: the run
  /// ends without waiting for it, and its result is dropped.
  void cancel() {
    if (isDone) return;
    _cancellation.cancel();
    for (final pending in _pending.values) {
      pending.decision.complete(
        const ApprovalDecision.deny(reason: 'cancelled'),
      );
    }
    _pending.clear();
  }

  void _emit(RunEvent event) {
    if (isDone) return;
    _events.add(event);
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }

  Future<void> _drive() async {
    try {
      for (var step = 1; ; step++) {
        final reply = await _generate(step);
        if (reply.toolCalls.isEmpty) {
          final value = reply.value;
          if (!reply.isComplete || value is! T) {
            throw SeiseiException(
              SeiseiErrorCode.decodeFailed,
              'The provider ended the reply without a $T value.',
              source: reply.output,
            );
          }
          _throwIfCancelled();
          _finish(RunFinished(output: reply.output), value);
          return;
        }
        if (step >= _maxSteps) {
          throw SeiseiException(
            SeiseiErrorCode.toolStepLimitExceeded,
            'The model was still calling tools after $_maxSteps steps.',
            source: reply.toolCalls,
          );
        }
        if (reply.finishReason == FinishReason.length) {
          throw SeiseiException(
            SeiseiErrorCode.truncated,
            'The reply hit the output token limit while calling tools, so '
            'the calls may be incomplete.',
            source: reply.toolCalls,
          );
        }
        final results = <GenerationMessage>[];
        for (final call in reply.toolCalls) {
          _throwIfCancelled();
          final result = await _runTool(step, call);
          results.add(GenerationMessage.toolResult(result));
        }
        _request = _request.appending([
          GenerationMessage.assistant(
            text: reply.text.isEmpty ? null : reply.text,
            toolCalls: reply.toolCalls,
          ),
          ...results,
        ]);
      }
    } on SeiseiException catch (error) {
      _fail(error);
    } on Object catch (error) {
      // Errors too: a run that never ends is worse than one that reports a
      // bug in a provider.
      _fail(
        SeiseiException(
          SeiseiErrorCode.unknown,
          '$error',
          source: error,
        ),
      );
    }
  }

  Future<_StepReply> _generate(int step) async {
    _throwIfCancelled();
    Object? output;
    final request = _request.tapDecode((raw) => output = raw);
    final text = StringBuffer();
    var toolCalls = const <ToolCall>[];
    GenerationChunk<T>? last;
    final chunks = StreamIterator(_provider.stream(request));
    try {
      while (await _abort.guard(chunks.moveNext())) {
        final chunk = chunks.current;
        if (chunk.delta case final delta? when delta.isNotEmpty) {
          text.write(delta);
          _emit(TextDelta(step: step, text: delta));
        }
        if (chunk.outputOps.isNotEmpty) {
          _emit(OutputPatch(step: step, ops: chunk.outputOps));
        }
        if (chunk.isDone) last = chunk;
      }
    } finally {
      // Not awaited: a provider that ignores the token may never finish.
      chunks.cancel().ignore();
    }
    toolCalls = last?.toolCalls ?? toolCalls;
    // Not an answer: a preview the model gave up on, or text beside the calls,
    // which the events already have as deltas.
    if (toolCalls.isNotEmpty) output = null;
    _emit(
      StepFinished(
        step: step,
        toolCalls: toolCalls,
        output: output,
        finishReason: last?.finishReason,
        usage: last?.usage,
      ),
    );
    return _StepReply(
      text: text.toString(),
      toolCalls: toolCalls,
      value: last?.value,
      output: output,
      isComplete: last != null,
      finishReason: last?.finishReason,
    );
  }

  Future<ToolResult> _runTool(int step, ToolCall call) async {
    final tool = _tools[call.name];
    if (tool == null) {
      final result = ToolResult(
        callId: call.id,
        name: call.name,
        content: 'No tool named "${call.name}" is available.',
        isError: true,
      );
      _emit(ToolFinished(step: step, result: result));
      return result;
    }
    _emit(ToolRequested(step: step, call: call, effect: tool.effect));
    // Nobody should be asked to approve a call that cannot run.
    if (tool.check(call) case final error?) {
      _emit(ToolFinished(step: step, result: error));
      return error;
    }

    final decision = await _approve(step, call, tool.effect);
    if (decision != null) {
      _emit(
        ApprovalDecided(
          step: step,
          callId: call.id,
          approved: decision.approved,
          reason: decision.reason,
        ),
      );
    }
    // Again: a listener may cancel while the approval is being recorded.
    _throwIfCancelled();
    final result = decision == null || decision.approved
        ? await _abort.guard(tool.invoke(call))
        : ToolResult(
            callId: call.id,
            name: call.name,
            content: {
              'error': 'denied',
              'reason': ?decision.reason,
            },
            isError: true,
          );
    _emit(ToolFinished(step: step, result: result));
    return result;
  }

  /// Returns `null` when the call needs no decision.
  Future<ApprovalDecision?> _approve(
    int step,
    ToolCall call,
    Effect effect,
  ) async {
    _throwIfCancelled();
    if (_policy.deny.contains(effect)) {
      return const ApprovalDecision.deny(reason: 'not allowed by policy');
    }
    if (!_policy.ask.contains(effect)) return null;
    final decision = Completer<ApprovalDecision>();
    _pending[call.id] = (call: call, decision: decision);
    _emit(ApprovalNeeded(step: step, call: call, effect: effect));
    final answer = await decision.future;
    _throwIfCancelled();
    return answer;
  }

  void _throwIfCancelled() {
    if (_cancellation.isCancelled) {
      throw const SeiseiException(
        SeiseiErrorCode.cancelled,
        'The run was cancelled.',
      );
    }
  }

  void _finish(RunFinished event, T value) {
    _emit(event);
    _result.complete(value);
    _changed.complete();
  }

  void _fail(SeiseiException cause) {
    // Whatever stopped first, the app asked for this.
    final error =
        _cancellation.isCancelled && cause.code != SeiseiErrorCode.cancelled
        ? SeiseiException(
            SeiseiErrorCode.cancelled,
            'The run was cancelled.',
            source: cause,
          )
        : cause;
    _emit(
      RunFailed(
        code: error.code,
        message: error.message,
        isQuota: error is RateLimitedException && error.isQuota,
        retryAfter: error.retryAfter,
      ),
    );
    _result.completeError(error);
    _changed.complete();
  }
}

final class _StepReply {
  const _StepReply({
    required this.text,
    required this.toolCalls,
    required this.value,
    required this.output,
    required this.isComplete,
    required this.finishReason,
  });

  final String text;
  final List<ToolCall> toolCalls;
  final Object? value;
  final Object? output;

  /// Whether the provider sent a final chunk.
  final bool isComplete;
  final FinishReason? finishReason;
}
