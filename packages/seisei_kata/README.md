# seisei_kata

kata agent sessions as [Seisei](https://github.com/karyalabs/seisei)
tools. The app decides what a model may see and change by granting it
scoped access to kata controllers; the model reads and acts through two
tools.

```dart
final session = AgentSession(
  grants: {'board': board.grant(visible: ids, writable: ids)},
  lifetime: const Duration(minutes: 15),
);

final run = client.run(
  GenerationRequest.text('Move the weather tile right'),
  tools: session.tools(),
);
```

- `kata_describe` (`Effect.read`) lists each grant: its kind, revision,
  allowed intents, writable IDs and visible state. A grant with more than
  `pageSize` items (25 by default) comes in pages the model can read on.
- `kata_apply` (`Effect.write` unless you pass `applyEffect`) applies one or
  more intents through a grant at the revision the model last saw. A move is
  one intent with the item's id, or a grab, several changes and a drop in the
  same call, so it needs one approval. It is left out when no grant allows an
  intent.

The apply tool's schema holds only the intents your grants allow, each with
its own typed fields. That makes it work with native tool calling, and with
an on-device model through
[`EmulatedTools`](https://github.com/karyalabs/seisei/blob/rebuild/packages/seisei/README.md).
For a small model, grant few intents and pass a smaller `pageSize`.

The session id stays in your code; the tools add it to each request. Every
outcome comes back to the model as a `code`:

| Code | What else the model gets |
| --- | --- |
| `changed`, `unchanged` | the fresh `grant` (its first page), and `stopped` when a later intent was rejected |
| `stale` | the fresh `grant` to decide again from |
| `denied`, `disabled`, `unavailable`, `invalid` | a `message` saying what was wrong |
| `expired`, `revoked` | a `message` telling it to stop |

An intent that ran before a rejection stays applied, as in kata itself.

Call `session.revoke()` when the run ends, or to cut the model off. That also
lets go of an item the model still holds; the controllers and other sessions
stay as they are. Pass a `prefix` to `tools()` when a run uses more than one
session.
