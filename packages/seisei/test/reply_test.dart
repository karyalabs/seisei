import 'package:seisei/provider.dart';
import 'package:seisei/seisei.dart';
import 'package:test/test.dart';

final GenerationRequest<Map<String, Object?>> _structured =
    GenerationRequest<Map<String, Object?>>.structured(
      prompt: 'Name it',
      schema: const ObjectSchema(required: {'title': StringSchema()}),
      fromJson: (json) => json,
    );

const _call = ToolCall(id: '1', name: 'save');

void main() {
  test('should read a reply inside one code fence', () {
    for (final text in [
      '{"title":"Hi"}',
      '```json\n{"title":"Hi"}\n```',
      '\n```\n{"title":"Hi"}```\n',
    ]) {
      expect(_structured.decodeText(text), {'title': 'Hi'}, reason: text);
    }
  });

  test('should not pass on a reply that is not whole', () {
    for (final (text, calls, reason, code) in [
      (null, [_call], FinishReason.length, SeiseiErrorCode.truncated),
      ('Saving', [_call], FinishReason.length, SeiseiErrorCode.truncated),
      ('', <ToolCall>[], FinishReason.length, SeiseiErrorCode.truncated),
      (null, [_call], FinishReason.contentFilter, SeiseiErrorCode.refused),
    ]) {
      expect(
        () => GenerationRequest.text('Hi').buildResponse(
          providerId: 'test',
          text: text,
          toolCalls: calls,
          finishReason: reason,
        ),
        throwsA(isA<SeiseiException>().having((e) => e.code, 'code', code)),
      );
    }
    expect(
      () => parseToolArguments('save', '{"a"', finishReason: .length),
      throwsA(
        isA<SeiseiException>().having(
          (e) => e.code,
          'code',
          SeiseiErrorCode.truncated,
        ),
      ),
    );
  });

  test('should not decode text next to a tool call as the answer', () {
    for (final text in [null, '', 'Let me look.']) {
      final response = _structured.buildResponse(
        providerId: 'test',
        text: text,
        toolCalls: const [_call],
      );
      expect(response.hasValue, isFalse);
      expect(response.toolCalls, [_call]);
      expect(response.finishReason, FinishReason.toolCalls);
    }
  });
}
