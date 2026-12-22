# Gemini provider

Status: implemented in `packages/seisei_gemini`.

## Goal

Give apps a cloud Gemini model behind the same contract as every other
provider, as the natural pair to the on-device Gemini Nano provider in
`seisei_android`.

## Configuration

- `model` is required; there is no default model, because Google renames
  and retires models often.
- `apiKey` is sent in `x-goog-api-key`, never in the URL, logs or errors.
- `baseUrl` defaults to `https://generativelanguage.googleapis.com/v1beta`.
  Requests go to `models/{model}:generateContent` and
  `models/{model}:streamGenerateContent?alt=sse`.
- `capabilities` default to structured generation, streaming, tool calling,
  multi-turn, stop sequences and seed. Image input is not reported until
  core messages carry images; `_parts(message)` is the one place a message
  becomes Gemini `parts`.
- `availability()` checks configuration only and never calls the network.
- Requests must be `PrivacyPolicy.cloudAllowed`.

## Request mapping

| Seisei | Gemini |
| --- | --- |
| `instructions`, system messages | `systemInstruction.parts[].text`, joined |
| user message | `user` turn, `text` part |
| assistant message | `model` turn; text part and `functionCall` parts |
| tool result | `user` turn, `functionResponse {id?, name, response: {result \| error}}` |
| `schema` | `generationConfig.responseMimeType: application/json` and `responseJsonSchema` (kiso `toJsonSchema()`) |
| `tools` | `tools[0].functionDeclarations[] {name, description, parametersJsonSchema}` |
| `temperature`, `maxOutputTokens`, `stopSequences`, `seed` | `generationConfig` fields of the same names |

Consecutive turns with the same role are merged, so parallel function
responses share one turn. Extra body fields go under the
`seisei.gemini.requestOptions` metadata key; `generationConfig` merges key by
key.

## Tool calls and thought signatures

Gemini 3 and later return an `id` with each `functionCall` and require the
first call part's `thoughtSignature` to come back unchanged. The provider
keeps the parts of the last 32 function-calling replies keyed by the first
call id and replays them. For an assistant message it has no record of, it
rebuilds the parts and puts the documented
`skip_thought_signature_validator` signature on the first call. When the API
sends no id, the provider makes one up with a private prefix and leaves it
out of the request.

## Response mapping

- Text is the candidate's non-thought `text` parts, joined; schema replies
  are parsed, validated with `checkOutput` and decoded.
- `STOP` is `stop` (or `toolCalls` when the reply called functions),
  `MAX_TOKENS` is `length`, anything else is `other`.
- Usage: `promptTokenCount` is input; `candidatesTokenCount` plus
  `thoughtsTokenCount` is output.
- Streaming: each SSE event is a partial response with new parts; text
  deltas feed the partial JSON parser, which emits `outputOps` and partial
  values. The final chunk carries the value, tool calls, finish reason and
  usage.

## Errors

| Condition | Code |
| --- | --- |
| HTTP 401/403, `UNAUTHENTICATED`, `PERMISSION_DENIED`, `API_KEY_INVALID` | `unauthorized` |
| HTTP 429, `RESOURCE_EXHAUSTED` | `rateLimited`, `retryAfter` from `RetryInfo.retryDelay` |
| HTTP 408/504, `DEADLINE_EXCEEDED` | `timeout` |
| `SAFETY`, `RECITATION`, `BLOCKLIST`, `PROHIBITED_CONTENT`, `SPII`, image safety finish reasons; `promptFeedback.blockReason` | `refused` |
| schema reply cut off by `MAX_TOKENS` | `truncated` |
| anything else | `providerUnavailable` |

`GeminiRetryPolicy` retries 408, 429, 500, 502, 503, 504 and connection
failures before the first byte.
