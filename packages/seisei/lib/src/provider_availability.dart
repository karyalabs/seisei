import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/error.dart';
import 'package:seisei/src/provider.dart';
import 'package:seisei/src/request.dart';

/// Asks [provider] whether it is available.
///
/// A provider that throws, such as a plugin missing on this platform, counts
/// as unavailable, so that a router can go on to the next one. One that does
/// not answer is given up on when [request] times out or is cancelled.
Future<ProviderAvailability> checkAvailability(
  SeiseiProvider provider, [
  GenerationRequest<Object?>? request,
]) async {
  final abort = GenerationAbort(
    timeout: request?.timeout,
    cancellation: request?.cancellation,
  );
  try {
    return await abort.guard(provider.availability());
  } on Object catch (error) {
    if (abort.isAborted) throw abort.exception;
    return ProviderAvailability.unavailable(
      error is SeiseiException
          ? error.message
          : 'Checking "${provider.id}" failed: $error',
    );
  } finally {
    abort.close();
  }
}
