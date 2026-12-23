import 'dart:convert';

/// Splits a `text/event-stream` body into the `data` of each event.
///
/// Event names, ids and comments are dropped: model APIs repeat what matters
/// in the data.
///
/// Some servers leave out the blank line after the last event, so what is
/// left at the end still counts when it is whole. An event the connection
/// was lost in is dropped.
Stream<String> serverSentData(Stream<List<int>> bytes) async* {
  final data = <String>[];
  final lines = bytes.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.isEmpty) {
      if (data.isNotEmpty) {
        yield data.join('\n');
        data.clear();
      }
    } else if (line.startsWith('data:')) {
      final value = line.substring(5);
      data.add(value.startsWith(' ') ? value.substring(1) : value);
    }
  }
  final last = data.join('\n');
  if (last == '[DONE]' || _isJson(last)) yield last;
}

bool _isJson(String source) {
  try {
    jsonDecode(source);
    return true;
  } on FormatException {
    return false;
  }
}
