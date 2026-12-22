# Image input

Status: implemented in `packages/seisei/lib/src/message.dart`,
`request.dart` and the OpenAI, Anthropic and Gemini providers.

## Goal

Let an app ask about a picture: "what is the total on this receipt",
"describe this photo", a screenshot turned into structured data. The request
stays provider-neutral and routes only to providers that can see images.

## API

```dart
final image = GenerationImage.bytes(bytes); // type read from the bytes
final remote = GenerationImage.url(Uri.parse('https://example.com/a.png'));

client.generateText('Describe it', images: [image]);
client.generateStructured(prompt: ..., images: [image], ...);
chat.send('What changed?', images: [before, after]); // a Conversation
GenerationMessage.user('What changed?', images: [before, after]);
```

- `GenerationImage.bytes(bytes, {mimeType})`. Supported types are
  `image/png`, `image/jpeg`, `image/webp` and `image/gif`
  (`GenerationImage.supportedMimeTypes`). The type is detected from the
  file signature; `image/jpg` is read as `image/jpeg`. It throws an
  `ArgumentError` for empty bytes, an unsupported type, bytes whose type
  cannot be detected without a `mimeType`, and a `mimeType` that disagrees
  with the detected type (Anthropic rejects such images).
- `GenerationImage.url(url)`. `https` only, fetched by the provider. A
  `data:` URL is decoded into the bytes form and validated the same way.
- Images belong to user messages. `GenerationMessage.images` is empty for
  other roles. Providers send a message's images before its text, in the
  order given, which is what Anthropic recommends and OpenAI accepts.
- `copyWith(prompt: ...)` replaces the last user message's text and keeps
  its images.

## Routing

`GenerationRequest.hasImages` is true when any message has images, and
`requiredCapabilities` then includes `ModelCapability.imageInput`. A router
skips providers that do not report it; calling such a provider directly
fails with `UnsupportedCapabilityException` (`unsupportedCapability`)
before anything is sent. Images are never dropped silently.

## Providers

| Provider | Wire form | Reports `imageInput` |
| --- | --- | --- |
| `OpenAiCompatibleProvider` | `{type: image_url, image_url: {url}}` parts, bytes as a base64 `data:` URL | by default; remove it for text-only models |
| `OpenAiResponsesProvider` (and `seisei_chatgpt`) | `{type: input_image, image_url}` parts | yes |
| `AnthropicProvider` | `{type: image, source: {type: base64, media_type, data}}` or `{type: url, url}` | yes |
| `GeminiProvider` | `{inlineData: {mimeType, data}}`, or `{fileData: {mimeType, fileUri}}` with a type guessed from the URL's extension | yes |
| Apple Foundation Models, Gemini Nano | not supported | no |

A text part follows the images and is left out when the text is empty.
Messages without images keep the plain string `content` form.

## Not yet

- Per-image detail or resolution hints (OpenAI `detail`).
- Images in tool results, and other media (audio, PDF).
- Size limits are the provider's; a too-large image fails with the
  provider's error.

## Saving

A message's JSON (`GenerationMessage.toJson`, used by saved conversations)
keeps images as `{"url": ...}`, or `{"mimeType": ..., "data": ...}` with
base64 bytes. Run logs record events, not requests, so they hold no images.
