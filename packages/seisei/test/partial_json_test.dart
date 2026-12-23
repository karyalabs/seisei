import 'package:seisei/provider.dart';
import 'package:test/test.dart';

void main() {
  group('PartialJsonParser', () {
    test('should return null for empty or non-container input', () {
      expect(PartialJsonParser().add(''), isNull);
      expect(PartialJsonParser().add('   '), isNull);
      expect(PartialJsonParser().add('Sure, here is'), isNull);
      expect(PartialJsonParser().add('"text"'), isNull);
    });

    test('should parse complete JSON unchanged', () {
      expect(PartialJsonParser().add('{"a":[1,2],"b":{"c":true}}'), {
        'a': [1, 2],
        'b': {'c': true},
      });
    });

    test('should close an open string value', () {
      expect(PartialJsonParser().add('{"title":"Hel'), {'title': 'Hel'});
    });

    test('should drop a partial key', () {
      expect(PartialJsonParser().add('{"a":1,"tit'), {'a': 1});
      expect(PartialJsonParser().add('{"a":1,"title"'), {'a': 1});
      expect(PartialJsonParser().add('{"a":1,"title":'), {'a': 1});
    });

    test('should drop trailing commas and partial literals', () {
      expect(PartialJsonParser().add('[1,2,'), [1, 2]);
      expect(PartialJsonParser().add('{"done":tr'), <String, Object?>{});
      expect(PartialJsonParser().add('{"n":-'), <String, Object?>{});
    });

    test('should close deeply nested containers', () {
      expect(PartialJsonParser().add('{"a":{"b":[{"c":["x'), {
        'a': {
          'b': [
            {
              'c': ['x'],
            },
          ],
        },
      });
    });

    test('should handle escapes inside strings', () {
      expect(PartialJsonParser().add(r'{"q":"say \"hi\"'), {'q': 'say "hi"'});
      expect(PartialJsonParser().add(r'{"q":"a\'), {'q': 'a'});
      expect(PartialJsonParser().add(r'{"q":"a\ud83d'), {'q': 'a'});
      expect(PartialJsonParser().add(r'{"q":"a\ud83d\ude00'), {'q': 'a😀'});
      expect(PartialJsonParser().add('{"q":"brace } inside'), {
        'q': 'brace } inside',
      });
    });
  });
}
