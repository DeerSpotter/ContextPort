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
## Folder requests

The starter reads current operation settings each time it is prepared. Begin with the task-specific request. Diagnostics remain available for permission or connection problems.

Use `request_folder` with an absolute directory in `path` and `text` set to one of these modes.

- `read` asks once for access to readable descendants for 15 minutes. Include the approved ID as `params.request_id` on subsequent relative list_files and read_file requests. Multiple folders can coexist. Include limit from 1 to 50 to receive the first listing on approval. Diagnostics reports active_read_folders. Revoke individual folders in Device Permissions. Switching chats or terminating the app clears them. WebDAV stays unchanged.
- `read_write` asks to replace the persistent shared folder, including WebDAV. Use ordinary relative requests afterward. Change reviews and existing device permissions still apply. Change or revoke the share in Device Permissions.

Rejecting leaves the previous selection intact. If mounting fails after approval, check the saved selection before retrying. Neither mode changes OS permissions.
