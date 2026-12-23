import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/provider_availability.dart';
import 'package:seisei/src/request.dart';

/// Checks a request before a provider sends it, for provider
/// implementations.
extension ProviderCheck on SeiseiProvider {
  /// Fails with a [SeiseiException] when this provider cannot serve
  /// [request]: it is unavailable, lacks a capability the request needs, or
  /// runs in the cloud and [GenerationRequest.privacyPolicy] is not
  /// [PrivacyPolicy.cloudAllowed].
  ///
  /// Set [streaming] when the request came through `stream`.
  Future<void> checkCanServe<T>(
    GenerationRequest<T> request, {
    bool streaming = false,
  }) async {
    final available = await checkAvailability(this, request);
    if (!available.isAvailable) {
      throw SeiseiException(
        SeiseiErrorCode.providerUnavailable,
        available.reason ?? 'Provider "$id" is unavailable.',
      );
    }
    final unsupported = {
      ...request.requiredCapabilities,
      if (streaming) ModelCapability.streaming,
    }.difference(available.capabilities);
    if (unsupported.isNotEmpty) {
      throw UnsupportedCapabilityException(
        providerId: id,
        unsupportedCapabilities: unsupported,
      );
    }
    final onDevice = available.capabilities.contains(
      ModelCapability.onDeviceInference,
    );
    if (!onDevice && request.privacyPolicy != PrivacyPolicy.cloudAllowed) {
      throw PrivacyPolicyRejectedException(request.privacyPolicy, id);
    }
  }
}
