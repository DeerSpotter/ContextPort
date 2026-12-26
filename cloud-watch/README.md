# ContextPort Cloud Watches (API 1)

Optional single-owner monitoring backend. The Worker checks approved external services independently of the iPhone or AI session. D1 stores watch identity, latest result, interval, expiry, retry state and an overlapping-cron lease. No device files, chat ID, provider credentials or Python execution are sent to the Worker.

## Deploy once

1. In this directory install Wrangler (`npm install`) and authenticate locally (`npx wrangler login`).
2. `npx wrangler d1 create contextport-watch`, then replace the explicit database_id placeholder in wrangler.jsonc with the returned ID.
3. Review GITHUB_REPOSITORIES (comma-separated allowed owner/repo names) and WATCH_ADAPTERS. For example a named adapter can be configured as {"example":{"url":"https://example.com/api/status","statusField":"state","success":["done"],"failure":["failed"]}}. Use only public, trusted, fixed HTTPS endpoints you control or approve. No query, redirects, arbitrary per-watch URLs or credentials. Do not use the example URL as a live service.
4. `npx wrangler d1 migrations apply contextport-watch --remote`.
5. Generate a unique random bearer secret of at least 32 printable characters; configure it with `npx wrangler secret put WATCH_TOKEN`. Never commit it or put it in chat or a URL.
6. Optional: `npx wrangler secret put GITHUB_TOKEN` with a narrowly scoped read-only Actions credential for only allowed repositories. Public GitHub runs can use unauthenticated API access; be aware of rate limits. This credential stays server-side and is never sent to JSON adapters.
7. `npx wrangler deploy`. In ContextPort Settings → Cloud Watches, enter the deployed HTTPS origin and the dedicated WATCH_TOKEN locally, verify and connect. No Cloudflare account API key is needed on the phone.

No Worker has been deployed or D1 provisioned by this source change. Verify the account's current limits before deployment. The placeholder database ID is intentionally not a real resource.

## Behavior

Create an exact GitHub run watch (optional full commit SHA) or named JSON adapter watch locally. The client persists a UUID before POST, so retries are idempotent. Cron checks due jobs every five minutes; individual watches support 5-minute to 24-hour intervals and up to seven-day expiry. Up to 16 active watches; at most 8 due checks per cron, so scheduling is best effort rather than an exact deadline. Upstream errors back off, obey retry/rate-limit headers within the configured cap, and do not mislabel network failure as a CI failure. Terminal states include completion, failure, cancellation, expiration. GitHub result includes verified run identity, conclusion, run URL and available artifact metadata; failure links to the run and existing CI self-reporting PR comment. Logs and artifact binaries are not collected. Terminal history expires after 30 days. Stop monitoring cancels the watch only, never the upstream workflow. Named JSON adapters use configurable terminal status values. Additional adapters are deployable as Worker config/code changes without an IPA build.

The native Cloud Watches screen stores watch records in Application Support and the dedicated Worker token in device-only Keychain. It polls cached D1 status while the app is foregrounded, only when a watch is due (or explicitly refreshed). Optional chat binding and automatic terminal result delivery require explicit local selection for that watch. The phone never sends a conversation ID to the Worker. Results go only to that original active authorized idle chat, using the existing ledger and exact composer/delivery checks. If the app is suspended, cloud checks continue; sending to ChatGPT resumes only when the app and original chat are active and ready. No APNs, push delivery, cloud login to ChatGPT, arbitrary cloud actions, or unattended native execution. If a Send is uncertain, never resend automatically. Review the local receipt or copy the terminal result. Chat can request cloud_watch_status with empty params for a summary or request_id equal to a watch UUID for details, scoped to that chat.

Tests: `npm test` runs pure worker spec and GitHub classification fixtures without credentials. Existing IPA portable preflight includes these tests. Deploy and validate real D1 scheduling, Keychain connection, foreground sync and terminal delivery before treating the integration as operational.

References: https://developers.cloudflare.com/workers/configuration/cron-triggers/ and https://developers.cloudflare.com/d1/worker-api/ .
