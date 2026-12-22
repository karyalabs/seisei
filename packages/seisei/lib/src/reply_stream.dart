import 'package:kiso/kiso.dart';
import 'package:seisei/src/partial_json.dart';
import 'package:seisei/src/reply.dart';
import 'package:seisei/src/request.dart';
import 'package:seisei/src/response.dart';

/// Turns the text deltas of one streamed reply into [GenerationChunk]s, for
/// provider implementations.
///
/// For a request with a schema, each chunk also carries the changes to the
/// JSON written so far ([GenerationChunk.outputOps]) and, once the decoder
/// can read it, a [GenerationChunk.partialValue].
///
/// ```dart
/// final reply = ReplyStream(request, providerId: id);
/// await for (final delta in deltas) {
///   yield reply.add(delta);
/// }
/// final value = request.decodeText(reply.text);
/// ```
final class ReplyStream<T> {
  /// Starts a reply to [request].
  ReplyStream(this.request, {required this.providerId})
    : _parser = request.schema == null ? null : PartialJsonParser();

  /// The request being answered.
  final GenerationRequest<T> request;

  /// Provider id put on every chunk.
  final String providerId;

  final PartialJsonParser? _parser;
  final _text = StringBuffer();
  Object? _snapshot;
  var _inJson = false;

  /// The whole reply so far, or `null` when the model wrote no text.
  String? get text => _text.isEmpty ? null : _text.toString();

  /// The chunk for the next [delta], with [rawValue] as its raw event.
  GenerationChunk<T> add(String delta, {Object? rawValue}) {
    _text.write(delta);
    var ops = const <ValueOp>[];
    T? partialValue;
    if (_preview(delta) case final snapshot?) {
      ops = diffJson(_snapshot ?? _emptyLike(snapshot), snapshot);
      _snapshot = snapshot;
      partialValue = request.decodePartial(snapshot);
    }
    return GenerationChunk<T>(
      providerId: providerId,
      delta: delta,
      partialValue: partialValue,
      outputOps: ops,
      rawValue: rawValue ?? delta,
    );
  }

  /// Models without constrained output may write a code fence or a sentence
  /// before the object, so parsing starts at the first brace.
  Object? _preview(String delta) {
    final parser = _parser;
    if (parser == null) return null;
    if (_inJson) return parser.add(delta);
    final start = delta.indexOf('{');
    if (start < 0) return null;
    _inJson = true;
    return parser.add(delta.substring(start));
  }

  static Object _emptyLike(Object snapshot) =>
      snapshot is List ? const <Object?>[] : const <String, Object?>{};
}
