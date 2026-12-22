# seisei_kata: kata agent sessions as tools

Status: implemented in `packages/seisei_kata` (issue #58).

## Goal

Let a model act on an app's interaction state (a board, a selection, a
picker) only where the app allows it, with the same guarantees kata gives
any agent: scoped grants, revision checks, revocation.

## Shape

`AgentSession.tools({prefix = 'kata', applyEffect = Effect.write, pageSize = 25})`
returns:

| Tool | Effect | Input | Result |
| --- | --- | --- | --- |
| `<prefix>_describe` | read | `{grant?, from?}` | `{code: ok, grants}`, or a rejection |
| `<prefix>_apply` | `applyEffect` | `{grant, revision, intents}` | `{code, grant, stopped?}`, or a rejection |

A rejection is `{code, message, grant?}`.

- **Schema.** `intents` is a list of a `Schema.tagged` on `type`, built from
  `KataIntent.schemas` for the intent types the grants allow when `tools()`
  is called. Grants that allow no intent are not offered to the apply tool.
  There are no open objects, so Apple Foundation Models can generate it.
  Two of kata's schemas are changed on the way:
  - The `\S` pattern on IDs is dropped. A guided generator may match a
    pattern against the whole text, which would allow one-letter IDs only.
    kata still rejects blank IDs.
  - `selection.update` maps IDs to flags; the model writes a list of
    `{id, selected}` and the tool makes the map.
- **Batches.** The input is always a list. One change to a tile is one intent
  with its `id`. Several, such as a move and a resize, take a grab, the changes
  and a drop, which would otherwise be a generation and an approval each. kata checks the types and the revision before anything runs,
  then applies in order and stops at the first rejection. The intents before
  it stay applied, so the result is `changed` with
  `stopped: {code, message}`, where the message starts with the index.
- **Pages.** A grant with more items than `pageSize` has
  `page: {from, total, next?}`. The model passes the grant's name and `next`
  as `from`. The tools keep kata's own cursor for each number, because it
  holds the session id, and it makes kata answer `stale` when the grant
  changed between two pages. Replies to `apply` carry the first page.
- **Session id.** The tools add it and the `kata.agent` envelope. The model
  never sees or sends it.
- **Results.** Every kata outcome is a tool result, not a tool error, with a
  message that says what to do next. `stale` carries that grant's fresh
  description. Arguments that break the schema are the usual
  `invalid_arguments` error from `Tool`.
- **Approval.** Grants decide what may change; Seisei's approval policy
  decides whether a change runs. With `ApprovalPolicy.standard` the apply
  tool asks first. Pass `applyEffect: Effect.read` only for grants whose
  changes are harmless to repeat, such as highlighting.
- **Names.** Tool names use `_` because OpenAI and Anthropic reject dots.

## Not checked

The schema passes the Foundation Models encoder, but no real on-device model
has generated from it yet. Its definition names contain the dots of kata's
wire types, such as `Grab_arrangement.grab`.
