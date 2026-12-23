import 'dart:async';
import 'dart:collection';

import 'package:seisei/seisei.dart';

/// A provider that answers each generation with the matching step of a
/// saved [RunLog], so a recorded run replays with no model and no network.
///
/// Generation `n` streams the text deltas and output patches of step `n`
/// in their recorded order, then the step's tool calls or its output. A
/// step that failed fails again with the recorded code and message.
final class ReplayProvider implements SeiseiProvider {
  /// Creates a provider that replays [log].
  ReplayProvider(this.log, {this.id = 'replay'});

  /// The run being replayed.
  final RunLog log;

  @override
  final String id;

  var _step = 0;

  @override
  Future<ProviderAvailability> availability() async {
    return const ProviderAvailability.available(
      capabilities: {
        ModelCapability.structuredGeneration,
        ModelCapability.streaming,
        ModelCapability.toolCalling,
        ModelCapability.multiTurn,
      },
    );
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    final chunks = await stream(request).toList();
    final last = chunks.last;
    if (last.toolCalls.isNotEmpty) {
      return GenerationResponse<T>.toolCalls(
        toolCalls: last.toolCalls,
        providerId: id,
        finishReason: last.finishReason,
        usage: last.usage,
      );
    }
    return GenerationResponse<T>(
      value: last.value as T,
      providerId: id,
      finishReason: last.finishReason,
      usage: last.usage,
    );
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    final step = ++_step;
    var lastFinished = 0;
    StepFinished? finished;
    RunFailed? failure;
    for (final event in log.events) {
      switch (event) {
        case TextDelta(step: final s, :final text) when s == step:
          yield GenerationChunk<T>(providerId: id, delta: text);
        case OutputPatch(step: final s, :final ops) when s == step:
          yield GenerationChunk<T>(providerId: id, outputOps: ops);
        case StepFinished(step: final s):
          if (s == step) finished = event;
          lastFinished = s;
        case RunFailed():
          failure = event;
        default:
      }
    }
    if (finished == null) {
      // The run ended in the generation after its last finished step.
      if (failure != null && step == lastFinished + 1) {
        throw switch (failure) {
          RunFailed(
            code: .rateLimited,
            :final message,
            :final isQuota,
            :final retryAfter,
          ) =>
            RateLimitedException(
              message,
              isQuota: isQuota,
              retryAfter: retryAfter,
            ),
          RunFailed(:final code, :final message, :final retryAfter) =>
            SeiseiException(code, message, retryAfter: retryAfter),
        };
      }
      throw StateError('The log has no step $step to replay.');
    }
    yield GenerationChunk<T>(
      providerId: id,
      toolCalls: finished.toolCalls,
      value: finished.toolCalls.isEmpty
          ? request.decode(finished.output)
          : null,
      finishReason: finished.finishReason,
      usage: finished.usage,
      isDone: true,
    );
  }
}

/// Replays [log]: [start] begins a run on a client backed by a
/// [ReplayProvider], and every approval is answered as the log answered it.
///
/// Returns the run once it is done, so a test can compare its log with the
/// recorded one:
///
/// ```dart
/// final run = await replayRun(saved, (client) => client.run(
///   request,
///   tools: [addTile],
/// ));
/// expect(run.log.events, saved.events);
/// ```
///
/// A run that was cancelled is cancelled after the same number of events. It
/// throws a [StateError] when the new run asks
/// for an approval the log never decided.
Future<Run<T>> replayRun<T>(
  RunLog log,
  Run<T> Function(SeiseiClient client) start,
) async {
  // In order per call id, since some servers repeat ids.
  final decisions = <String, Queue<ApprovalDecision>>{};
  for (final event in log.events) {
    if (event case ApprovalDecided(
      :final callId,
      :final approved,
      :final reason,
    )) {
      (decisions[callId] ??= Queue()).add(
        approved
            ? const ApprovalDecision.approve()
            : ApprovalDecision.deny(reason: reason),
      );
    }
  }
  final wasCancelled = switch (log.events.lastOrNull) {
    RunFailed(code: .cancelled) => true,
    _ => false,
  };
  final run = start(SeiseiClient(provider: ReplayProvider(log)));
  await for (final event in run.events) {
    // As far as the recorded run got before the app cancelled it.
    if (wasCancelled && run.log.events.length >= log.events.length - 1) {
      run.cancel();
      continue;
    }
    if (event case ApprovalNeeded(:final call)) {
      final decided = decisions[call.id];
      if (decided == null || decided.isEmpty) {
        run.cancel();
        throw StateError('The log has no decision for call "${call.id}".');
      }
      run.decide(call.id, decided.removeFirst());
    }
  }
  return run;
}
