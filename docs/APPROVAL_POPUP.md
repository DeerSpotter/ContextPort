# Native approval popup
The foreground authorized ChatGPT conversation displays a native overlay for pending file creation/replacement/deletion, installed custom-tool execution and separate result release, agent delegation and separate result release, and general decisions. Existing approval models, permission checks and result-delivery paths remain authoritative. One request at a time is displayed, with a pending count; Later preserves the request and displays a reopen control. Other conversations cannot review these requests through the popup. Native settings and other screens retain their original review controls. No background or system-wide alert is promised.

## General decision tool
Discover `request_approval` in diagnostics' `ai_approval_tools`.
```text
[[CP_REQUEST]]
{"id":"approval-example-01","workspace":"contextport","operation":"request_approval","params":{"text":"Approve this specific proposed plan?"}}
[[/CP_REQUEST]]
```
The question is displayed verbatim (8 KiB maximum). Explicit local Approve or Reject returns the corresponding decision and boolean in the original GF_COMPLETE. A rejected decision is a successfully delivered decision, not approval. No executable code, file access, permission change or automatic follow-up action is implied. Each action requiring its own review still requires that review. The session-local question is not automatically replayed after an interruption. Use Settings > Device Permissions > Allow general approval requests to disable this tool. Existing operation-level approval policies remain separate.

Agent registry: a known task-origin conversation cannot be newly bound as a worker. Unbind retains the enrolled UUID; active delegations must be completed/cancelled first. Previously used automatic target threads remain isolated by the existing historical-task guard.

Validation pending: native compilation and physical iPhone popup review. No IPA build initiated by this change.