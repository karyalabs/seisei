import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';

/// Deterministic fake provider for tests and examples.
///
/// It refuses a request a real provider would refuse: while it is not
/// [available], when a capability is missing from [capabilities], and,
/// unless they include [ModelCapability.onDeviceInference], when the
/// request's privacy policy keeps it on the device.
final class FakeProvider implements SeiseiProvider {
  /// Creates a fake provider.
  const FakeProvider({
    required this.id,
    required this.capabilities,
    required this.rawValue,
    this.available = true,
    this.streamDeltas = const [],
    this.streamPartialRawValues = const [],
  });

  @override
  final String id;

  /// Capabilities exposed by this fake provider.
  final Set<ModelCapability> capabilities;

  /// Raw generation value.
  final Object? rawValue;

  /// Whether this fake provider is available.
  final bool available;

  /// Scripted stream deltas.
  final List<String> streamDeltas;

  /// Scripted raw partial values decoded into typed stream snapshots.
  final List<Object?> streamPartialRawValues;

  @override
  Future<ProviderAvailability> availability() async {
    if (!available) {
      return const ProviderAvailability.unavailable('Fake unavailable.');
    }

    return ProviderAvailability.available(capabilities: capabilities);
  }

  @override
  Future<GenerationResponse<T>> generate<T>(
    GenerationRequest<T> request,
  ) async {
    await checkCanServe(request);

    return GenerationResponse<T>(
      value: request.decodeValue(rawValue),
      providerId: id,
      rawValue: rawValue,
    );
  }

  @override
  Stream<GenerationChunk<T>> stream<T>(GenerationRequest<T> request) async* {
    await checkCanServe(request, streaming: true);

    for (final delta in streamDeltas) {
      yield GenerationChunk<T>(providerId: id, delta: delta, rawValue: delta);
    }

    for (final partialRawValue in streamPartialRawValues) {
      yield GenerationChunk<T>(
        providerId: id,
        partialValue: request.decode(partialRawValue),
        rawValue: partialRawValue,
      );
    }

    yield GenerationChunk<T>(
      providerId: id,
      value: request.decodeValue(rawValue),
      rawValue: rawValue,
      isDone: true,
    );
  }
}
