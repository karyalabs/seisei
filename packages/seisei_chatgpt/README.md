# seisei_chatgpt

Sign in with ChatGPT for Seisei. A person signs in with their ChatGPT
account and the app's requests use their Plus or Pro plan, through the
public OpenAI Responses API, with no API key.

This follows OpenAI's documented flow for open-source and locally run apps
([Sign in with ChatGPT](https://developers.openai.com/siwc/quickstart)):

- The app registers itself during the first sign-in
  (`client_id=dynamic_agent_client`) and keeps the client id OpenAI issues.
- The system browser returns to a loopback address on the device
  (`http://127.0.0.1:<port>/auth/callback`), with PKCE, `state` and `nonce`.
- Requests go to `https://api.openai.com/v1/responses` with `store: false`
  and `stream: true`.
- Refresh tokens rotate; refreshes never overlap. Sign-out revokes the
  refresh token.

People choose how much of their plan each app may use at
[chatgpt.com/settings/usage](https://chatgpt.com/settings/usage). Paid or
hosted apps need OpenAI's approval first (its interest form).

It uses `dart:io`, so it runs on Android, iOS and desktop, not the web.

## Getting started

[Add `seisei`, `seisei_openai` and `seisei_chatgpt` from
git](../../README.md#install-from-git).

```dart
final account = ChatGptAccount(store: mySecureStore, appName: 'Canvas');
await account.restore();

if (!account.isSignedIn) {
  await account.signIn(
    // The system browser: SFSafariViewController or Chrome Custom Tabs,
    // never a web view.
    openBrowser: (url) => launchUrl(url, mode: LaunchMode.inAppBrowserView),
    closeBrowser: closeInAppWebView,
  );
}

final models = await account.models();
final client = SeiseiClient(
  provider: account.provider(model: models.first.slug),
);
```

Implement `ChatGptStore` over the platform's secure storage (Keychain,
Android Keystore): it holds the refresh token.

When the app has used the share of the plan the person allowed, requests
fail with a `RateLimitedException` that has `isQuota` set. `RetryPolicy` never
retries it; send the person to `ChatGptAccount.usageSettings`.

A failed token refresh ends the sign-in only when OpenAI says the refresh
token is no longer good. Offline, requests fail with `network`, and when
OpenAI is busy with `providerUnavailable`; the person stays signed in.

A plan takes no `temperature` or `maxOutputTokens`, so the provider does not
send them.

Requests leave the device, so they need `PrivacyPolicy.cloudAllowed` or a
router with `allowCloudFallback: true`.
