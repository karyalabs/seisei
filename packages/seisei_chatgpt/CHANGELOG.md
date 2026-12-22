## Unreleased

- A failed token refresh signs the person out only when OpenAI says the
  refresh token is no longer good, not for a rate limit or an outage. New
  `ChatGptAuthErrorCode.unavailable` covers those, and `models()` refreshes
  the token once on a 401.
- Requests made offline fail with `network`, not `unauthorized`.
- `provider()` takes `retry`, and no longer sends `temperature`,
  `max_output_tokens` or `system` messages, which plans reject.
- Signing out during a token refresh no longer signs the person back in.
- The plan's usage limit is a `RateLimitedException` with `isQuota` set.
- `provider()` accepts images: the Responses provider it builds reports
  `ModelCapability.imageInput` and sends them as `input_image` parts.

- When the code exchange right after a new registration returns
  `invalid_grant`, authorize once more with the issued client id, as
  OpenAI's guide says.
- Save the client id OpenAI issues as soon as the callback brings it, so a
  sign-in that fails at the token exchange does not register the same host
  again on the next try.
- New `ChatGptAuthErrorCode.rejected` for requests OpenAI refuses; `denied`
  now means only that the person declined. Messages carry OpenAI's error
  and description.

## 0.3.0-dev.0

- First release. `ChatGptAccount` signs a person in with ChatGPT (OAuth
  with PKCE, a loopback callback and dynamic client registration, as
  OpenAI documents for open-source and locally run apps), keeps the tokens
  fresh, lists the models their plan offers and builds an
  `OpenAiResponsesProvider` that bills their plan.
