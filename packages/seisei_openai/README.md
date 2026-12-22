# seisei_openai

OpenAI-compatible chat completions provider for
[Seisei](https://github.com/karyalabs/seisei). One provider covers OpenAI,
Azure OpenAI, OpenRouter, Ollama, LM Studio, and any other server that
implements `POST /chat/completions`. It is pure Dart, so it works on Android,
web, Windows, Linux, and Apple platforms alike.

## Getting started

```sh
dart pub add seisei:^0.3.0-dev.0 seisei_openai:^0.3.0-dev.0
```

The quickest server to try is a local one. With
[Ollama](https://ollama.com) running and `ollama pull llama3.2` done:

<!-- readme-snippet: check -->
```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';

Future<void> main() async {
  final client = SeiseiClient(
    provider: OpenAiCompatibleProvider(
      model: 'llama3.2',
      baseUrl: Uri.parse('http://localhost:11434/v1'),
      // The server is on this machine, so on-device requests may use it.
      runsOnDevice: true,
    ),
  );

  await for (final chunk in client.stream(
    GenerationRequest.text('Write a haiku about typed data.'),
  )) {
    if (chunk.delta case final delta?) print(delta);
  }
}
```

For a hosted model, see the next section: keep the API key on a server.


## Usage

```dart
import 'package:seisei/seisei.dart';
import 'package:seisei_openai/seisei_openai.dart';

final provider = OpenAiCompatibleProvider(
  model: 'gpt-4.1-mini',
  // Your backend: it adds the API key and forwards to OpenAI.
  baseUrl: Uri.parse('https://api.example.com/llm/v1'),
  // A short-lived token for your backend, fetched before each request.
  headersProvider: () async => {
    'authorization': 'Bearer ${await session.accessToken()}',
  },
  retry: const RetryPolicy(),
);
final client = SeiseiClient(provider: provider);

final reply = await client.generate(
  GenerationRequest.text(
    'Summarise this note in one line.',
    privacyPolicy: PrivacyPolicy.cloudAllowed,
    timeout: const Duration(seconds: 30),
  ),
);
```

### Keeping the API key secret

An API key inside a mobile, desktop or web app is not secret: anyone with the
app can pull it out of the binary or watch it on the network. In apps, call
the model through a backend you control, as above, and authenticate to that
backend with a short-lived token through `headersProvider`. Pass `apiKey`
directly only from code that never ships to users, such as a server or a
command-line tool:

```dart
// Server or CLI only. Never ship this in an app.
final provider = OpenAiCompatibleProvider(
  model: 'gpt-4.1-mini',
  apiKey: Platform.environment['OPENAI_API_KEY'],
);
```

### Errors, retries and usage

Failures are `SeiseiException`s with these codes. When the server sent an
error, `source` is an `OpenAiApiError` with its code and message.

| Condition | Code |
| --- | --- |
| Unreachable server, or a stream lost halfway | `network` |
| 401, 402 or 403, `invalid_api_key`, or `headersProvider` threw | `unauthorized` |
| 429 | `rateLimited`, with `retryAfter` from `Retry-After` |
| Used-up credit, a spend or usage limit, or the ChatGPT plan limit | `rateLimited` with `isQuota` |
| `context_length_exceeded` | `contextLengthExceeded` |
| Any other 4xx, such as an unknown model | `invalidRequest` |
| 408 or 504 | `timeout` |
| Any other 5xx | `providerUnavailable` |
| A refusal, or an empty content-filter reply | `refused` |
| A structured reply, a tool call or an empty reply cut off by the output limit | `truncated` |

`retry: RetryPolicy()` retries `network`, `timeout`, `rateLimited` and
`providerUnavailable`, with exponential backoff and jitter, and never a
used-up quota. A stream is only retried before its first event. Without a
policy the first failure is reported.

Responses and the final stream chunk carry `finishReason` and token `usage`.
Streams ask for usage with `stream_options.include_usage`; pass
`streamUsage: false` for a server that rejects it.

The provider sends data to a remote server, so it only serves requests whose
privacy policy is `PrivacyPolicy.cloudAllowed`, and it never reports
`ModelCapability.onDeviceInference`. Other policies fail with
`PrivacyPolicyRejectedException` before any request is sent. To use it as a
fallback for on-device-preferred requests, put it after an on-device provider
in a `SeiseiRouter` created with `allowCloudFallback: true`.

### Other servers

| Server | Configuration |
| --- | --- |
| Ollama | `baseUrl: Uri.parse('http://localhost:11434/v1')` |
| LM Studio | `baseUrl: Uri.parse('http://localhost:1234/v1')` |
| OpenRouter | `baseUrl: Uri.parse('https://openrouter.ai/api/v1')`, `apiKey` |
| Azure OpenAI | `baseUrl` set to `https://{resource}.openai.azure.com/openai/deployments/{deployment}`, `headers: {'api-key': key}`, `queryParameters: {'api-version': '2024-10-21'}` |

Requests count as leaving the device, so by default the provider only serves
`PrivacyPolicy.cloudAllowed`. For a server on the same device, such as
Ollama or LM Studio on `localhost`, pass `runsOnDevice: true`: the provider
then reports `onDeviceInference` and serves on-device requests. It asserts
that the base URL is a loopback address.

Remove capabilities the model lacks with `capabilities:` so `SeiseiRouter`
skips the provider for those requests. Set `strictSchemas: false` for servers
that reject OpenAI strict mode.

## Structured output

Set the request's `schema` to an `ObjectSchema`. It is sent as a
`json_schema` response format, and the reply is parsed and validated against
the schema before your decoder runs. Invalid replies throw a
`SeiseiException` with `decodeFailed`.

```dart
const citySchema = ObjectSchema(
  name: 'City',
  required: {
    'name': StringSchema(),
    'population': IntegerSchema(minimum: 0),
  },
);

final request = GenerationRequest.structured(
  prompt: 'Describe the largest city in Japan.',
  schema: citySchema,
  fromJson: City.fromJson,
  privacyPolicy: PrivacyPolicy.cloudAllowed,
  instructions: 'Answer with facts only.',
  options: const GenerationOptions(temperature: 0),
);
```

The schema, instructions, conversation and options are provider-neutral, so
the same request also runs on the other providers. For a body field that
Seisei has no typed option for, use the request's metadata:

```dart
metadata: {
  OpenAiCompatibleProvider.requestOptionsMetadataKey: {'top_p': 0.9},
},
```

`maxOutputTokens` is sent as `max_completion_tokens` to OpenAI and to Azure's
`/openai/v1` API, whose newer models require it, and as `max_tokens` to other
servers. For a reasoning model behind an Azure deployment URL, pass
`outputLimitField: 'max_completion_tokens'`.

`OpenAiResponsesProvider(usesChatGptPlan: true)` leaves out `temperature` and
`maxOutputTokens`, which OpenAI rejects on requests billed to a ChatGPT plan.
In tool loops the Responses provider sends the model's encrypted reasoning back
with its calls, so it can go on from there. The reasoning is kept in memory
only: reuse one provider for a conversation, as a new one sends the calls and
results without it.

In strict mode every field is listed as required and optional fields accept
`null`. A `null` for a field that is optional and not nullable is dropped
before your decoder runs, so the field is absent, as if the model had left it
out.

## Streaming

`stream` reads server-sent events. Each chunk carries the text `delta`. With a
response schema, chunks also carry `outputOps` (value patch ops) computed
from the partial JSON so far, and `partialValue` when the partial JSON decodes. The
last chunk has `isDone` set and the decoded `value`.

## Tool calls

`GenerationRequest.tools` are sent as function tools. Requested calls come
back on `GenerationResponse.toolCalls` and on the terminal stream chunk's
`toolCalls`, with streamed argument deltas already joined. When the model
only calls tools, `hasValue` is `false` and the decoder does not run.

Send results back as `GenerationMessage.toolResult(...)` messages, or let
`SeiseiClient.run` run the whole loop with typed tools.

## Images

Images on user messages (`GenerationRequest(images: [...])`) are sent as
`image_url` parts in chat completions and `input_image` parts in the
Responses API: bytes as a base64 `data:` URL, URLs as they are. Both
providers report `ModelCapability.imageInput` by default; leave it out of
`capabilities` for a text-only model so a router skips it.

## Responses API

`OpenAiResponsesProvider` talks to `POST /responses` instead of chat
completions. It always streams over the wire, and sends `store: false`
unless you set `store`. Stop sequences and seeds are not part of the
Responses API, so it does not report those capabilities.

```dart
final provider = OpenAiResponsesProvider(
  model: 'gpt-5.5',
  headersProvider: () async => {'authorization': 'Bearer ${await token()}'},
);
```

To bill a person's ChatGPT plan instead of an API key, sign them in with
`package:seisei_chatgpt`, which builds this provider for you.

## Local smoke check

Tests use a local fake server and never touch the network. To try a real
model, run Ollama and:

```sh
ollama pull llama3.2
OLLAMA_MODEL=llama3.2 dart run example/ollama_smoke.dart
# or, from the repository root
dart tool/validate.dart --local-ollama
```
