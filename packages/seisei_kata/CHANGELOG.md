## 0.3.0-dev.0

- First release. `AgentSession.tools()` turns a kata agent session into
  Seisei tools: `kata_describe` reads the grants (`Effect.read`) and
  `kata_apply` applies intents through a grant at a revision
  (`Effect.write` by default, so the standard approval policy asks).
- `kata_apply` takes a list of `intents`, applied in order, so a move is one
  call and one approval. This replaces the single open `intent` object of
  earlier development builds.
- Its schema has the exact fields of each intent the grants allow, with no
  open objects, so on-device models can fill it.
- Grants with more than `pageSize` items are read in pages.
- Rejections come back with a `code` and a `message` for the model. `stale`
  carries the fresh `grant` instead of every grant.
