import 'package:seisei/src/capability.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';

/// A typed generation provider.
abstract interface class SeiseiProvider {
  /// Stable provider identifier.
  String get id;

  /// Returns the provider's current availability and capabilities.
  Future<ProviderAvailability> availability();

  /// Generates a typed response.
  Future<GenerationResponse<T>> generate<T>(GenerationRequest<T> request);

  /// Streams typed chunks when supported, the last one with
  /// [GenerationChunk.isDone] set.
  ///
  /// Like [generate], it must stop when [GenerationRequest.cancellation]
  /// fires. `SeiseiClient.stream` fires it when the listener cancels.
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request);
}
