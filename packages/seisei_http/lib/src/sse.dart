import 'dart:convert';

/// Splits a `text/event-stream` body into the `data` of each event.
///
/// Event names, ids and comments are dropped: model APIs repeat what matters
/// in the data.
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
  if (data.isNotEmpty) yield data.join('\n');
}
