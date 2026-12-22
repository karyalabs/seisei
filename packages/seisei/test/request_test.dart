import 'dart:typed_data';

import 'package:seisei/seisei.dart';
import 'package:test/test.dart';

final _png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10, 0]);

const _schema = ObjectSchema(
  name: 'Draft',
  required: {'title': StringSchema()},
);

void main() {
  group('GenerationRequest', () {
    test('should hold a single user message for a prompt', () {
      final request = GenerationRequest<String>(
        prompt: 'Hello',
        decode: (raw) => raw! as String,
      );

      expect(request.messages, [const GenerationMessage.user('Hello')]);
      expect(request.prompt, 'Hello');
      expect(request.isMultiTurn, isFalse);
      expect(request.requiredCapabilities, {
        ModelCapability.structuredGeneration,
      });
    });

    test('should reject an empty conversation', () {
      expect(
        () => GenerationRequest<String>.conversation(
          messages: const [],
          decode: (raw) => '',
        ),
        throwsArgumentError,
      );
    });

    test('should derive required capabilities from the request', () {
      final request = GenerationRequest<String>.conversation(
        messages: const [
          GenerationMessage.system('Be brief.'),
          GenerationMessage.user('Hi'),
          GenerationMessage.assistant(text: 'Hello'),
          GenerationMessage.user('Again'),
        ],
        decode: (raw) => '',
        capabilities: const {},
        schema: _schema,
        tools: const [ToolDefinition(name: 'a', description: 'b')],
        options: const GenerationOptions(stopSequences: ['END'], seed: 1),
      );

      expect(request.prompt, 'Again');
      expect(request.isMultiTurn, isTrue);
      expect(request.requiredCapabilities, {
        ModelCapability.structuredGeneration,
        ModelCapability.toolCalling,
        ModelCapability.multiTurn,
        ModelCapability.stopSequences,
        ModelCapability.seed,
      });
    });

    test('should not count system messages as turns', () {
      final request = GenerationRequest<String>.conversation(
        messages: const [
          GenerationMessage.system('Rules'),
          GenerationMessage.user('Hi'),
        ],
        decode: (raw) => '',
      );

      expect(request.isMultiTurn, isFalse);
    });

    test('should replace the last user message when copying a prompt', () {
      final request = GenerationRequest<String>.conversation(
        messages: const [
          GenerationMessage.user('First'),
          GenerationMessage.assistant(text: 'Reply'),
          GenerationMessage.user('Second'),
        ],
        decode: (raw) => '',
        schema: _schema,
        instructions: 'Rules',
      );

      final copy = request.copyWith(
        prompt: 'Changed',
        clearSchema: true,
        clearInstructions: true,
      );

      expect(copy.messages.map((message) => message.text), [
        'First',
        'Reply',
        'Changed',
      ]);
      expect(copy.schema, isNull);
      expect(copy.instructions, isNull);
    });

    test('should decode a structured reply through fromJson', () {
      final request = GenerationRequest<String>.structured(
        prompt: 'Draft',
        schema: _schema,
        fromJson: (json) => json['title']! as String,
      );

      expect(request.schema, _schema);
      expect(request.decode({'title': 'Hi'}), 'Hi');
      expect(
        () => request.decode('not an object'),
        throwsA(
          isA<SeiseiException>().having(
            (e) => e.code,
            'code',
            SeiseiErrorCode.decodeFailed,
          ),
        ),
      );
    });
  });

  group('GenerationImage', () {
    test('should detect the type of each supported image format', () {
      final cases = {
        'image/png': _png,
        'image/jpeg': [0xFF, 0xD8, 0xFF, 0xE0],
        'image/gif': 'GIF89a'.codeUnits,
        'image/webp': 'RIFF\x00\x00\x00\x00WEBPVP8 '.codeUnits,
      };
      for (final MapEntry(key: type, value: bytes) in cases.entries) {
        final image = GenerationImage.bytes(Uint8List.fromList(bytes));
        expect(image.mimeType, type);
      }
    });

    test('should reject images providers cannot read', () {
      final cases = <String, GenerationImage Function()>{
        'empty': () => GenerationImage.bytes(Uint8List(0)),
        'unknown': () => GenerationImage.bytes(Uint8List.fromList([1, 2])),
        'unsupported': () => GenerationImage.bytes(
          Uint8List.fromList([1, 2]),
          mimeType: 'image/tiff',
        ),
        'mismatch': () => GenerationImage.bytes(_png, mimeType: 'image/jpeg'),
        'http': () => GenerationImage.url(Uri.parse('http://a.test/x.png')),
      };
      for (final MapEntry(key: name, value: create) in cases.entries) {
        expect(create, throwsArgumentError, reason: name);
      }
    });

    test('should decode a data URL into bytes', () {
      final url = Uri.dataFromBytes(_png, mimeType: 'image/png');

      final image = GenerationImage.url(url);

      expect(image, GenerationImage.bytes(_png));
      expect(image.dataUrl, startsWith('data:image/png;base64,'));
    });

    test('should require image input and keep images on a new prompt', () {
      final image = GenerationImage.bytes(_png);
      final request = GenerationRequest<String>(
        prompt: 'Describe it',
        images: [image],
        decode: (raw) => '$raw',
      );

      expect(
        request.requiredCapabilities,
        contains(ModelCapability.imageInput),
      );
      expect(
        request.copyWith(prompt: 'And the colors?').messages.single,
        GenerationMessage.user('And the colors?', images: [image]),
      );
    });
  });

  group('GenerationResponse', () {
    test('should throw when reading the value of a tool-call reply', () {
      const response = GenerationResponse<String>.toolCalls(
        toolCalls: [ToolCall(id: '1', name: 'a')],
        providerId: 'p',
      );

      expect(response.hasValue, isFalse);
      expect(() => response.value, throwsStateError);
    });
  });

  group('ToolResult', () {
    test('should encode non-string content as JSON text', () {
      const result = ToolResult(
        callId: '1',
        name: 'lookup',
        content: {'ok': true},
      );

      expect(result.contentText, '{"ok":true}');
      expect(
        const ToolResult(callId: '1', name: 'x', content: 'plain').contentText,
        'plain',
      );
    });
  });

  test('should read null on a non-nullable optional field as absent', () {
    final schema = ObjectSchema(
      required: {
        'title': const Schema.string(),
        'items': const Schema.list(
          ObjectSchema(optional: {'note': Schema.string()}),
        ),
      },
      optional: {
        'score': const Schema.integer(),
        'tag': const Schema.string().nullable(),
      },
    );

    expect(
      schema.checkOutput({
        'title': 'Milk',
        'items': [
          {'note': null},
        ],
        'score': null,
        'tag': null,
      }),
      {
        'title': 'Milk',
        'items': [<String, Object?>{}],
        'tag': null,
      },
    );
    expect(
      () => schema.checkOutput({'title': null, 'items': <Object?>[]}),
      throwsA(isA<SeiseiException>()),
    );
  });
}
