/// Building blocks for writing a `SeiseiProvider`.
///
/// Apps only need `package:seisei/seisei.dart`. A provider package imports
/// this library as well, for the parts every provider has in common:
///
/// - [ProviderCheck] rejects a request the provider cannot serve.
/// - [GenerationAbort] stops a request on timeout or cancellation.
/// - [ReplyDecoding] checks and decodes a finished reply, and turns it into
///   a response.
/// - [ReplyStream] turns text deltas into chunks, with partial values and
///   patches for structured output.
/// - [parseToolArguments] reads a tool call's arguments from JSON text.
///
/// Providers for HTTP APIs also want `package:seisei_http`.
library;

import 'package:seisei/src/cancellation.dart';
import 'package:seisei/src/provider_check.dart';
import 'package:seisei/src/reply.dart';
import 'package:seisei/src/reply_stream.dart';

export 'src/cancellation.dart' show GenerationAbort;
export 'src/partial_json.dart';
export 'src/provider_check.dart';
export 'src/reply.dart';
export 'src/reply_stream.dart';
