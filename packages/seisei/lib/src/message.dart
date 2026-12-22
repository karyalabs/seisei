import 'dart:convert';
import 'dart:typed_data';

import 'package:kiso/kiso.dart';
import 'package:meta/meta.dart';
import 'package:seisei/src/capability.dart';
import 'package:seisei/src/tool.dart';

/// Who wrote a [GenerationMessage].
enum GenerationRole {
  /// The app's own instructions to the model, such as its persona or rules.
  system,

  /// The person using the app.
  user,

  /// The model, in an earlier turn.
  assistant,

  /// The result of a tool the model called.
  tool,
}

/// An image sent to the model with a user message.
///
/// Create one from encoded image [bytes] (PNG, JPEG, WebP or GIF) or from
/// an `https` [url] the provider fetches itself. Requests that carry images
/// need [ModelCapability.imageInput], so a router only sends them to
/// providers that can see them.
///
/// ```dart
/// final receipt = GenerationImage.bytes(await file.readAsBytes());
/// final request = GenerationRequest.structured(
///   prompt: 'What is the total on this receipt?',
///   images: [receipt],
///   schema: receiptSchema,
///   fromJson: Receipt.fromJson,
/// );
/// ```
@immutable
final class GenerationImage {
  /// An image from its encoded [bytes].
  ///
  /// The [mimeType] is read from the bytes when omitted. Throws an
  /// [ArgumentError] when [bytes] is empty, when the type is not one of
  /// [supportedMimeTypes], when it cannot be detected, or when [mimeType]
  /// disagrees with the bytes (providers reject such images).
  factory GenerationImage.bytes(Uint8List bytes, {String? mimeType}) {
    if (bytes.isEmpty) {
      throw ArgumentError.value(bytes, 'bytes', 'Must not be empty.');
    }
    final detected = detectMimeType(bytes);
    final declared = mimeType == null ? null : _normalize(mimeType);
    if (declared != null && !supportedMimeTypes.contains(declared)) {
      throw ArgumentError.value(
        mimeType,
        'mimeType',
        'Unsupported image type. Use one of '
            '${supportedMimeTypes.join(', ')}.',
      );
    }
    if (declared != null && detected != null && declared != detected) {
      throw ArgumentError.value(
        mimeType,
        'mimeType',
        'The bytes are $detected, not $declared.',
      );
    }
    final type = declared ?? detected;
    if (type == null) {
      throw ArgumentError.value(
        mimeType,
        'mimeType',
        'Could not detect the image type. Send PNG, JPEG, WebP or GIF '
            'bytes, or pass mimeType.',
      );
    }
    return GenerationImage._(bytes: bytes, mimeType: type);
  }

  /// An image at [url], which the provider downloads.
  ///
  /// [url] must be `https`. A `data:` URL is decoded into
  /// [GenerationImage.bytes]. Throws an [ArgumentError] for any other
  /// scheme.
  factory GenerationImage.url(Uri url) {
    if (url.scheme == 'data') {
      final data = url.data!;
      return GenerationImage.bytes(
        data.contentAsBytes(),
        mimeType: data.mimeType,
      );
    }
    if (url.scheme != 'https' || url.host.isEmpty) {
      throw ArgumentError.value(url, 'url', 'Must be an https URL.');
    }
    return GenerationImage._(url: url);
  }

  /// Decodes an image written by [toJson].
  ///
  /// Throws a [DecodeException] for anything [toJson] would not write, such
  /// as invalid base64 or a type that disagrees with the bytes.
  factory GenerationImage.fromJson(Map<String, Object?> json) {
    final isUrl = json.containsKey('url');
    (isUrl ? _urlSchema : _bytesSchema).check(json);
    if (json['mimeType'] case final String type
        when !supportedMimeTypes.contains(_normalize(type))) {
      throw DecodeException(
        'Unsupported image type "$type".',
        path: '/mimeType',
        source: json,
      );
    }
    final path = isUrl ? '/url' : '/data';
    try {
      return isUrl
          ? GenerationImage.url(Uri.parse(json['url']! as String))
          : GenerationImage.bytes(
              base64Decode(json['data']! as String),
              mimeType: json['mimeType']! as String,
            );
    } on FormatException catch (error) {
      throw DecodeException(error.message, path: path, source: json);
      // The constructors validate the image; from stored JSON a bad one is
      // bad data, not a programming mistake.
      // ignore: avoid_catching_errors
    } on ArgumentError catch (error) {
      throw DecodeException('${error.message}', path: path, source: json);
    }
  }

  const GenerationImage._({this.bytes, this.mimeType, this.url});

  static const _urlSchema = ObjectSchema(required: {'url': StringSchema()});

  static const _bytesSchema = ObjectSchema(
    required: {'mimeType': StringSchema(), 'data': StringSchema()},
  );

  /// Image types every image-capable provider accepts.
  static const Set<String> supportedMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/gif',
  };

  /// The type of the encoded image in [bytes], read from its first bytes,
  /// or `null` when it is not one of [supportedMimeTypes].
  static String? detectMimeType(List<int> bytes) {
    bool startsWith(List<int> prefix, [int offset = 0]) {
      if (bytes.length < offset + prefix.length) return false;
      for (var i = 0; i < prefix.length; i++) {
        if (bytes[offset + i] != prefix[i]) return false;
      }
      return true;
    }

    if (startsWith(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
      return 'image/png';
    }
    if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
    if (startsWith(ascii.encode('GIF87a')) ||
        startsWith(ascii.encode('GIF89a'))) {
      return 'image/gif';
    }
    if (startsWith(ascii.encode('RIFF')) &&
        startsWith(ascii.encode('WEBP'), 8)) {
      return 'image/webp';
    }
    return null;
  }

  static String _normalize(String mimeType) {
    final type = mimeType.split(';').first.trim().toLowerCase();
    return type == 'image/jpg' ? 'image/jpeg' : type;
  }

  /// The encoded image, or `null` for a [url] image.
  final Uint8List? bytes;

  /// The image type, such as `image/png`, or `null` for a [url] image.
  final String? mimeType;

  /// Where the provider downloads the image, or `null` for [bytes].
  final Uri? url;

  /// [bytes] as base64, or `null` for a [url] image.
  String? get base64Data => switch (bytes) {
    final bytes? => base64Encode(bytes),
    null => null,
  };

  /// A `data:` URL for [bytes], or [url] itself. This is the form
  /// OpenAI-style APIs take.
  String get dataUrl => switch (bytes) {
    final bytes? => 'data:$mimeType;base64,${base64Encode(bytes)}',
    null => url.toString(),
  };

  /// This image as JSON: `url`, or `mimeType` with base64 `data`.
  Map<String, Object?> toJson() => url != null
      ? {'url': '$url'}
      : {'mimeType': mimeType, 'data': base64Data};

  @override
  bool operator ==(Object other) {
    return other is GenerationImage &&
        other.mimeType == mimeType &&
        other.url == url &&
        _bytesEqual(other.bytes, bytes);
  }

  @override
  int get hashCode => Object.hash(mimeType, url, bytes?.length);

  @override
  String toString() => url != null
      ? 'GenerationImage($url)'
      : 'GenerationImage($mimeType, ${bytes!.length} bytes)';
}

bool _bytesEqual(Uint8List? a, Uint8List? b) {
  if (a == null || b == null) return a == b;
  return _listEquals(a, b);
}

/// One turn of a conversation sent with a generation request.
///
/// Build messages with the named constructors. A user message carries text
/// and, optionally, [images]; providers send the images before the text.
@immutable
final class GenerationMessage {
  /// A system message with the app's [text] instructions.
  const GenerationMessage.system(String this.text)
    : role = GenerationRole.system,
      images = const [],
      toolCalls = const [],
      toolResult = null;

  /// A user message with [text] and the [images] it refers to, if any.
  ///
  /// A message with images needs [ModelCapability.imageInput].
  const GenerationMessage.user(String this.text, {this.images = const []})
    : role = GenerationRole.user,
      toolCalls = const [],
      toolResult = null;

  /// An earlier model reply, with the [toolCalls] it made, if any.
  const GenerationMessage.assistant({this.text, this.toolCalls = const []})
    : role = GenerationRole.assistant,
      images = const [],
      toolResult = null;

  /// The result of a tool call, sent back so the model can continue.
  const GenerationMessage.toolResult(ToolResult this.toolResult)
    : role = GenerationRole.tool,
      text = null,
      images = const [],
      toolCalls = const [];

  const GenerationMessage._({
    required this.role,
    required this.text,
    required this.images,
    required this.toolCalls,
    required this.toolResult,
  });

  /// Decodes a message written by [toJson].
  ///
  /// Decoding is strict: an unknown `role`, a missing or mistyped field, or
  /// a field the role does not take throws a [DecodeException] with a JSON
  /// Pointer into [json].
  factory GenerationMessage.fromJson(Map<String, Object?> json) {
    final role = json['role'];
    switch (role) {
      case 'system':
        _systemSchema.check(json);
        return GenerationMessage.system(json['text']! as String);
      case 'user':
        _userSchema.check(json);
        final images = (json['images'] as List<Object?>?) ?? const [];
        return GenerationMessage.user(
          json['text']! as String,
          images: [
            for (var i = 0; i < images.length; i++)
              _under(
                '/images/$i',
                () => GenerationImage.fromJson((images[i]! as Map).cast()),
              ),
          ],
        );
      case 'assistant':
        _assistantSchema.check(json);
        final calls = (json['toolCalls'] as List<Object?>?) ?? const [];
        return GenerationMessage.assistant(
          text: json['text'] as String?,
          toolCalls: [
            for (var i = 0; i < calls.length; i++)
              _under(
                '/toolCalls/$i',
                () => ToolCall.fromJson((calls[i]! as Map).cast()),
              ),
          ],
        );
      case 'tool':
        _toolSchema.check(json);
        return GenerationMessage.toolResult(
          _under(
            '/result',
            () => ToolResult.fromJson((json['result']! as Map).cast()),
          ),
        );
      default:
        throw DecodeException(
          'Unknown message role "$role".',
          path: '/role',
          source: json,
        );
    }
  }

  static const _systemSchema = ObjectSchema(
    required: {'role': StringSchema(), 'text': StringSchema()},
  );

  static const _userSchema = ObjectSchema(
    required: {'role': StringSchema(), 'text': StringSchema()},
    optional: {'images': ListSchema(ObjectSchema(allowUnknown: true))},
  );

  static const _assistantSchema = ObjectSchema(
    required: {'role': StringSchema()},
    optional: {
      'text': StringSchema(),
      'toolCalls': ListSchema(ObjectSchema(allowUnknown: true)),
    },
  );

  static const _toolSchema = ObjectSchema(
    required: {
      'role': StringSchema(),
      'result': ObjectSchema(allowUnknown: true),
    },
  );

  /// Who wrote this message.
  final GenerationRole role;

  /// Text content, `null` for tool results and for assistant turns that only
  /// call tools.
  final String? text;

  /// Images in a user message, in the order given. Empty for other roles.
  final List<GenerationImage> images;

  /// Tool calls the model made in an assistant turn.
  final List<ToolCall> toolCalls;

  /// The tool result carried by a [GenerationRole.tool] message.
  final ToolResult? toolResult;

  /// This message as JSON: a `role` (`system`, `user`, `assistant` or
  /// `tool`) and the fields that role uses (`text`, `images`, `toolCalls`,
  /// `result`).
  /// Absent fields are left out.
  Map<String, Object?> toJson() => {
    'role': role.name,
    'text': ?text,
    if (images.isNotEmpty)
      'images': [for (final image in images) image.toJson()],
    if (toolCalls.isNotEmpty)
      'toolCalls': [for (final call in toolCalls) call.toJson()],
    if (toolResult case final result?) 'result': result.toJson(),
  };

  /// This message with its own copies of [images] and [toolCalls], so a
  /// caller that reuses its list, such as a composer that clears its
  /// attachments after sending, does not change it.
  @internal
  GenerationMessage snapshot() {
    if (images.isEmpty && toolCalls.isEmpty) return this;
    return GenerationMessage._(
      role: role,
      text: text,
      images: List.unmodifiable(images),
      toolCalls: List.unmodifiable(toolCalls),
      toolResult: toolResult,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is GenerationMessage &&
        other.role == role &&
        other.text == text &&
        _listEquals(other.images, images) &&
        _listEquals(other.toolCalls, toolCalls) &&
        other.toolResult == toolResult;
  }

  @override
  int get hashCode => Object.hash(
    role,
    text,
    Object.hashAll(images),
    Object.hashAll(toolCalls),
    toolResult,
  );

  @override
  String toString() {
    final images = this.images.isEmpty
        ? ''
        : ' +${this.images.length} image(s)';
    return 'GenerationMessage(${role.name}: ${text ?? toolResult}$images)';
  }
}

/// Provider-neutral sampling options.
///
/// [temperature] and [maxOutputTokens] are hints: a provider leaves out one
/// its API does not accept, as `AnthropicProvider` does with [temperature].
/// [stopSequences] and [seed] need [ModelCapability.stopSequences] and
/// [ModelCapability.seed]; a request that sets them is only routed to
/// providers that report those capabilities.
@immutable
final class GenerationOptions {
  /// Creates generation options. Unset fields use the provider's defaults.
  const GenerationOptions({
    this.temperature,
    this.maxOutputTokens,
    this.stopSequences = const [],
    this.seed,
  });

  /// Sampling temperature, usually from 0 (most deterministic) to 2.
  final double? temperature;

  /// Most tokens the model may generate in its reply.
  final int? maxOutputTokens;

  /// Sequences that end generation when the model produces them.
  final List<String> stopSequences;

  /// Seed for reproducible sampling, where the provider supports it.
  final int? seed;

  /// Whether no option is set.
  bool get isEmpty =>
      temperature == null &&
      maxOutputTokens == null &&
      stopSequences.isEmpty &&
      seed == null;

  @override
  bool operator ==(Object other) {
    return other is GenerationOptions &&
        other.temperature == temperature &&
        other.maxOutputTokens == maxOutputTokens &&
        _listEquals(other.stopSequences, stopSequences) &&
        other.seed == seed;
  }

  @override
  int get hashCode => Object.hash(
    temperature,
    maxOutputTokens,
    Object.hashAll(stopSequences),
    seed,
  );
}

/// Runs [decode], putting [path] in front of any [DecodeException] path.
T _under<T>(String path, T Function() decode) {
  try {
    return decode();
  } on DecodeException catch (error) {
    throw error.under(path);
  }
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
