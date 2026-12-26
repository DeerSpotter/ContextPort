# ContextPort agent orchestration — first integrated stage

Based on the saved December 6 development conversation: preserve provider-profile identity and session isolation; introduce a durable lifecycle and effect outbox rather than an independent polling daemon.

## Identity and permissions

Settings → Tools → Agent Orchestrator. Explicitly enroll a signed-in non-guest profile and enable reviewed agent tasks. Each enrollment has a persisted UUID, independent of its display name and the currently selected tab. It identifies the local login slot, not a verified remote account ID. Observed logout, profile removal, or explicit revocation invalidates the enrollment and cancels its tasks; re-enrollment allocates a new ID. An account change that is not detected by the provider remains a limitation: verify the displayed account before approving transfer.

No credentials, cookies, file grants or historical context are transferred with a task. Each task prompt is individually reviewed, as is its result before release. Guest profiles are not enrolled. The existing active authorized saved ChatGPT conversation and AI permission gate are required for chat-side tools. Data is stored atomically in Application Support/ContextPortAgents-v1.json and survives an in-place IPA update that preserves the app container. A corrupt record fails closed; no silent replacement. Deleting the app/container is not an upgrade or backup.

## Commands

The existing command bridge now recognizes three operations:

- agent_list, params {}: locally enrolled, enabled agent IDs and adapter capabilities.
- agent_delegate, params {"agent_id":"<ID>","text":"<task>"}: creates a reviewable durable task, not a claim of execution. Duplicate origin/request ID returns the same task only for identical inputs.
- agent_status, params {"request_id":"<task UUID>"}: recovery/status; omit request_id for that origin's task list. Results are withheld until approved release.

The existing completion watcher delivers released terminal results under agent-<task UUID> only to the originating active saved conversation, using the same receipt-ledger draft/submission/reconciliation mechanism as cloud watch results. No resend after uncertain submission. A completed result is retained if the origin is not active. The initial queue response and later completion event are distinct.

## Provider adapters and workflow

1. Select an enrolled agent ID from agent_list and propose a task. Open Agent Orchestrator to inspect exact origin, prompt and target.
2. Open the intended target profile. For ChatGPT, load a saved target conversation. In the review screen approve transfer; the unique task prompt is copied and the selected profile opens. The user pastes and sends it. No draft is replaced and no provider is silently automated.
3. For ChatGPT, the existing foreground watcher checks the bound target's latest complete assistant turn only when the exact latest user turn matches the unique prompt. Other providers use a functional manual handoff and user-supplied response, explicitly marked unverified. Automatic provider-specific submission and capture for Claude, Gemini, Grok and DeepSeek are not implemented.
4. Review the response and release it to the originating chat. Reopen that chat to receive the deferred result.

## Durable limits and remaining work

32 active tasks, 512 retained tasks and 512 enrollment records; 64 KiB prompt/result limits. Agent lifecycle events are routed into explicit native live capture without message contents or secrets. Capture runs only for matching active ChatGPT target threads and is throttled. Cloud watches remain independent; the Worker does not access provider sessions. No monkey patching or new external dependency. Future adapters should implement verified provider-specific submission, correlation and completion before enabling automatic delegation; a background WebView is not assumed to stay alive under iOS suspension. Export/cleanup of the new store and cross-device synchronization are not implemented.

Validation: source integration only; no new IPA build or physical-device validation initiated. Verify enrollment persistence, duplicate request identity, account switch/logout cancellation, two-profile target isolation, exact prompt completion, rejected stale/streaming results, origin-scoped release and uncertain delivery recovery on the next requested build.

## Integrated provider adapters (stage 2)

Bind a dedicated saved conversation for each enrolled profile in Agent Orchestrator. Open each target once, then use the native bind action. Subsequent tasks can be approved and dispatched while a different profile remains selected. The foreground runner operates on the existing isolated session pool; it never switches the selected provider, navigates a target, restores a new session, or overwrites an unrelated draft. After restart, the bound conversation must be opened/loaded again before dispatch. No guarantee of background WebKit execution or provider-specific UI compatibility.

Each provider now has an explicit host, saved-thread route, editor, send, stop and role/final-action adapter. The role selectors reuse existing extraction evidence; composer/send/final-control identities are conservative candidates, not live-device-verified contracts. Unknown or ambiguous DOM, attachments, account logout, changed routes, and incomplete responses fail closed. The approved prompt is correlated against the latest user turn; ChatGPT uses its existing active-branch completion metadata, while other providers require final action evidence scoped to the response and two matching observations separated by at least five seconds. These DOM markers are heuristic, not provider APIs. If the site changes or no final proof is available, the reviewed manual handoff/result remains functional.

A durable insertion intent and submission intent precede mutations. Only an exact retained draft may progress to Send; a click that cannot be confirmed is never retried. The driver observes the existing conversation for evidence instead of blindly replaying. All actions remain subject to the local approval toggle, enrolled profile, exact saved thread, enabled provider, and foreground application lifecycle. Responses still require local release before origin delivery. Dedicated ChatGPT target threads do not execute local CP commands, because agent outputs must remain data rather than trigger device operations. This is a deliberate isolation boundary; use a separate saved chat for local tools.

Native compilation, authenticated provider fixtures and on-device verification have not been performed. No IPA build was triggered. UI selectors for non-ChatGPT providers are initial adapter candidates, and DeepSeek may not expose an accessible Send identity on some builds. There is no automatic provider authentication or background polling service.
