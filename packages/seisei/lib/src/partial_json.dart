import 'dart:convert';

/// Builds immutable previews from successive JSON text deltas.
///
/// Only the open containers are copied for a preview. Closed subtrees can
/// safely be shared with earlier chunks and skipped by the patch diff.
/// The final response must still be decoded from the original text.
final class PartialJsonParser {
  final _stack = <_Frame>[];
  final _token = StringBuffer();
  bool _quoted = false;
  String _escape = '';
  bool _failed = false;
  Object? _root;

  /// Whether the whole value has been read. Later text adds nothing.
  bool get isDone => _stack.isEmpty && _root != null;

  /// Consumes one delta and returns the current preview, if available.
  Object? add(String delta) {
    write(delta);
    return preview();
  }

  /// Consumes one delta without building a preview.
  void write(String delta) {
    if (_failed) return;
    try {
      for (var i = 0; i < delta.length; i++) {
        _consume(delta[i]);
      }
    } on FormatException {
      _failed = true;
    }
  }

  /// The value read so far, or `null` when there is none or the text is not
  /// JSON. It costs as much as the part of the value that is still open.
  Object? preview() {
    if (_failed) return null;
    try {
      if (_stack.isEmpty) return _root;
      var child = _previewToken();
      for (final frame in _stack.reversed) {
        child = frame.snapshot(child);
      }
      return child;
    } on FormatException {
      _failed = true;
      return null;
    }
  }

  void _consume(String c) {
    if (_quoted) {
      if (_escape.isNotEmpty) {
        _escape += c;
        if (_escape[1] != 'u' || _escape.length == 6) {
          _token.write(jsonDecode('"$_escape"') as String);
          _escape = '';
        }
      } else if (c == r'\') {
        _escape = c;
      } else if (c == '"') {
        _quoted = false;
        final value = _takeToken();
        final frame = _stack.last;
        if (frame.needsKey) {
          frame
            ..key = value
            ..state = _State.colon;
        } else {
          frame.commit(value);
        }
      } else if (c.codeUnitAt(0) < 32) {
        throw const FormatException();
      } else {
        _token.write(c);
      }
      return;
    }

    final space = c == ' ' || c == '\n' || c == '\r' || c == '\t';
    if (_token.isNotEmpty) {
      if (!space && c != ',' && c != ']' && c != '}') {
        _token.write(c);
        return;
      }
      _stack.last.commit(_literal(_takeToken()));
    }
    if (space) return;
    if (_stack.isEmpty) {
      // Text after the value, such as a closing code fence, adds nothing.
      if (_root != null) return;
      if (c != '{' && c != '[') throw const FormatException();
      _stack.add(_Frame(c));
      return;
    }

    final frame = _stack.last;
    if (c == frame.closer &&
        (frame.state == _State.first || frame.state == _State.separator)) {
      final value = _stack.removeLast().snapshot(_absent);
      if (_stack.isEmpty) {
        _root = value;
      } else {
        _stack.last.commit(value);
      }
    } else if (frame.state == _State.separator && c == ',') {
      frame.state = _State.next;
    } else if (frame.state == _State.colon && c == ':') {
      frame.state = _State.value;
    } else if (c == '"' && (frame.needsKey || frame.needsValue)) {
      _quoted = true;
    } else if (frame.needsValue && (c == '{' || c == '[')) {
      _stack.add(_Frame(c));
    } else if (frame.needsValue && '-0123456789tfn'.contains(c)) {
      _token.write(c);
    } else {
      throw const FormatException();
    }
  }

  String _takeToken() {
    final text = _token.toString();
    _token.clear();
    return text;
  }

  Object? _previewToken() {
    if (_stack.last.needsKey) return _absent;
    if (_quoted) {
      final text = _token.toString();
      // An emoji escaped as two halves waits for its second half.
      final isSplit =
          text.isNotEmpty &&
          text.codeUnitAt(text.length - 1) & 0xFC00 == 0xD800;
      return isSplit ? text.substring(0, text.length - 1) : text;
    }
    if (_token.isEmpty) return _absent;
    final text = _token.toString();
    if (text == '-') return _absent;
    for (final literal in const ['true', 'false', 'null']) {
      if (literal.startsWith(text)) {
        return literal == text ? jsonDecode(text) : _absent;
      }
    }
    // Keep the last complete number while waiting for fractional or
    // exponent digits.
    return _literal(text.replaceFirst(_unfinishedNumber, ''));
  }
}

/// Decodes a number, boolean or null. A number too large for a double cannot
/// be written as JSON again, so it is an error.
Object? _literal(String text) {
  final value = jsonDecode(text);
  if (value is double && !value.isFinite) throw const FormatException();
  return value;
}

final _unfinishedNumber = RegExp(r'(?:\.|[eE][+-]?)$');
const _absent = Object();

enum _State { first, next, colon, value, separator }

final class _Frame {
  _Frame(String opener) : closer = opener == '{' ? '}' : ']';

  final String closer;
  final _fields = <String, Object?>{};
  final _items = <Object?>[];
  _State state = _State.first;
  late String key;

  bool get _atEntry => state == _State.first || state == _State.next;
  bool get needsKey => closer == '}' && _atEntry;
  bool get needsValue => state == _State.value || closer == ']' && _atEntry;

  void commit(Object? value) {
    if (closer == '}') {
      _fields[key] = value;
    } else {
      _items.add(value);
    }
    state = _State.separator;
  }

  // JSON null is a real value, distinct from an unfinished token.
  Object snapshot(Object? child) {
    final include = !identical(child, _absent);
    if (closer == ']') {
      return List<Object?>.unmodifiable(include ? [..._items, child] : _items);
    }
    return Map<String, Object?>.unmodifiable(
      include ? {..._fields, key: child} : _fields,
    );
  }
}
