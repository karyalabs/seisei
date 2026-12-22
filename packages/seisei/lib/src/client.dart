import 'package:kiso/kiso.dart';
import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/message.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';
import 'package:seisei/src/run.dart';
import 'package:seisei/src/tool.dart';

/// Provider-backed entrypoint for typed Seisei generation.
final class SeiseiClient {
  /// Creates a client that delegates to [provider].
  const SeiseiClient({required this.provider});

  /// Provider used for generation.
  ///
  /// This may be a concrete provider, a `SeiseiRouter`, or a test double.
  final SeiseiProvider provider;

  /// Generates a typed response through the configured provider.
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request) {
    return provider.generate(request);
  }

  /// Streams typed chunks through the configured provider.
  ///
  /// Cancelling the subscription stops the request, even while the model is
  /// silent, just as cancelling the request's token does.
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) {
    return cancellableStream(
      request.cancellation,
      (cancellation) =>
          provider.stream(request.copyWith(cancellation: cancellation)),
    );
  }

  /// Answers [prompt] in text.
  ///
  /// A shortcut for [generate] with [GenerationRequest.text]. Use [stream]
  /// to show the answer as it is written, or `Conversation` for a chat.
  Future<GenerationResponse<String>> generateText(
    String prompt, {
    List<GenerationImage> images = const [],
    String? instructions,
    GenerationOptions options = const GenerationOptions(),
    PrivacyPolicy privacyPolicy = PrivacyPolicy.onDevicePreferred,
    Duration? timeout,
    CancellationToken? cancellation,
  }) {
    return generate(
      GenerationRequest.text(
        prompt,
        images: images,
        instructions: instructions,
        options: options,
        privacyPolicy: privacyPolicy,
        timeout: timeout,
        cancellation: cancellation,
      ),
    );
  }

  /// Generates a value that matches [schema], decoded with [fromJson].
  ///
  /// A shortcut for [generate] with [GenerationRequest.structured].
  Future<GenerationResponse<T>> generateStructured<T>({
    required String prompt,
    required ObjectSchema schema,
    required T Function(Map<String, Object?> json) fromJson,
    List<GenerationImage> images = const [],
    String? instructions,
    GenerationOptions options = const GenerationOptions(),
    PrivacyPolicy privacyPolicy = PrivacyPolicy.onDevicePreferred,
    Duration? timeout,
    CancellationToken? cancellation,
  }) {
    return generate(
      GenerationRequest<T>.structured(
        prompt: prompt,
        images: images,
        schema: schema,
        fromJson: fromJson,
        instructions: instructions,
        options: options,
        privacyPolicy: privacyPolicy,
        timeout: timeout,
        cancellation: cancellation,
      ),
    );
  }

  /// Starts a [Run]: generates, runs the [tools] the model calls, and sends
  /// their results back until the model answers without calling a tool.
  ///
  /// Calls to tools whose effect [approval] asks about wait for
  /// [Run.decide]. A run still calling tools after [maxSteps] generations
  /// fails with [SeiseiErrorCode.toolStepLimitExceeded].
  Run<T> run<T>(
    GenerationRequest<T> request, {
    List<Tool<Object?, Object?>> tools = const [],
    ApprovalPolicy approval = ApprovalPolicy.standard,
    int maxSteps = 8,
  }) {
    return Run<T>(
      provider: provider,
      request: request,
      tools: tools,
      approval: approval,
      maxSteps: maxSteps,
    );
  }
}
