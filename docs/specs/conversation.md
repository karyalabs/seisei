# Conversations

Status: implemented on the `rebuild` branch.

## Why

Almost every app that talks to a model keeps a chat. Each one rebuilt the
same loop: keep a message list, send it with each turn, feed tool calls and
results back, save it, and handle retries. `Run` does one turn; nothing
kept the turns together.

## Shape

`Conversation(client, instructions:, history:, tools:, approval:,
maxSteps:, maxMessages:, options:, privacyPolicy:)` in `package:seisei`
(pure Dart).

- `send(text, images:)` returns a `Run<String>`;
  `ask<T>(text, schema:, fromJson:, images:)` a typed `Run<T>`;
  `sendRequest(request, tools:)` sends any `GenerationRequest`, whose `messages` are
  the new turn (for per-turn options or metadata). The request gets the
  conversation's `instructions` when it has none, and the turn may call the
  conversation's tools as well as its own `tools`.
- `timeout` applies to each generation of a turn started with `send` or
  `ask`.
- `privacyPolicy` (default `onDevicePreferred`) applies to `send` and `ask`.
  `sendRequest` keeps the request's own policy. Without a router that allows
  cloud fallback, a chat with a cloud provider needs `cloudAllowed`.
- One turn at a time. Starting another while `isBusy` throws `StateError`.
  `activeRun` is the turn in progress and `pending` its messages, so a UI
  can show the user's message before the answer lands.
- `changes` is a broadcast `Stream<void>` that fires after `history`,
  `pending` or `failed` changes (pure Dart, no `ChangeNotifier`).
  `close()` cancels the active run and closes it. Starting a turn after that
  throws `StateError`.

## History

A turn starts at a user message. When its run finishes, the turn is
appended in one step, rebuilt from the run's events the same way `Run`
builds its follow-up requests:

1. the turn's own messages (the user message);
2. for each step that called tools, `assistant(text?, toolCalls)` (text is
   that step's `TextDelta`s, absent when empty), then one `toolResult` per
   `ToolFinished`, in call order;
3. the final `assistant(text)`: the raw output when it is a string, its JSON
   text for a structured answer, otherwise the last step's text.

So the next request carries exactly what the model saw.

A run that fails or is cancelled changes nothing in `history`. Its turn is
kept in `failed` until the next turn starts, `undo()` or `clear()`.

- `retry()` sends the `failed` turn again; with none, it takes the last turn
  out of `history` and sends its user messages again. The new answer replaces
  the old one, or the old turn comes back when the run fails; `toJson()`
  keeps the old turn meanwhile. The original `CancellationToken` is not
  reused, so a cancelled turn can be retried. A turn sent in this
  session keeps its request (and result type); a turn restored from JSON is
  sent again as text.
- `undo()` drops the `failed` turn, or else the last turn in `history`, and
  returns its messages.
- `clear()` empties the history.

## Context limit

With `maxMessages`, each request carries at most that many messages from
history plus the new turn. Whole turns are dropped from the oldest, so a
tool call is never separated from its result; system messages in history are
always kept, and the new turn is sent whole even if it alone is longer.
`history` keeps every message.

## Saving

`toJson()` writes only the history, as a kiso envelope:

```json
{
  "format": "seisei.conversation",
  "version": 1,
  "body": {
    "messages": [
      {"role": "user", "text": "Weather in Pune?"},
      {"role": "assistant", "toolCalls": [
        {"id": "a", "name": "weather", "arguments": {"city": "Pune"}}]},
      {"role": "tool", "result": {
        "callId": "a", "name": "weather", "content": "sunny", "isError": false}},
      {"role": "assistant", "text": "Sunny."}
    ]
  }
}
```

Instructions, tools and policies are the app's and are passed again to
`Conversation.fromJson(json, client, ...)`, so a saved chat picks up a newer
system prompt. A turn in progress is not saved, and neither is `failed`.

Images on a user message are saved with it, as `images: [{"url": ...}]` or
`[{"mimeType": ..., "data": ...}]` with base64 bytes, so a chat with photos
can be large.

Message JSON lives in one place, `GenerationMessage.toJson` and
`GenerationMessage.fromJson`. Decoding is strict: an unknown role, a missing or mistyped field,
or a field the role does not take throws kiso's `DecodeException` with a
JSON Pointer such as `/body/messages/1/toolCalls/0/arguments`; another
version throws it with `unsupported_version`.
