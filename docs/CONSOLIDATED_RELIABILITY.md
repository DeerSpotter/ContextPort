# Consolidated reliability increment

This increment preserves the current embedded MCP/WebDAV service and TrollStore signing configuration. It adds persistent request receipts before execution, prevents automatic replay after interruption, recognizes manually submitted GF_COMPLETE IDs, keeps the foreground monitor alive during manual scans, identifies the exact packaged commit/build, exposes service restart and receipt recovery, and allows local Python editing and catalog export. Existing approved Python imports and rollback remain available.

Receipt records contain request keys, operation names, timestamps and phases, not file results. A claimed operation may have been interrupted before completion: inspect chat and pending approvals before issuing a new ID. The ledger fails closed if its storage is inaccessible or corrupt. It does not guarantee exactly-once network delivery. No new privileged executor, remote arbitrary code invocation, or signing changes are introduced.

Outstanding work: full dynamic MCP custom-tool invocation with per-tool approval, native terminal/process execution, unified filesystem backend, event-driven capture beyond polling, transfer retries, transactional extension health checks, full update manager, LAN TLS, native helper on-device diagnosis, multi-provider adapters and physical-device tests. No new stubs.

## Compact composer and reviewed custom tool discovery

The compact Send control no longer inherits the editor width threshold. Automatic submission waits up to 12 seconds for readiness, reports the specific blocker, revalidates the active conversation before clicking, and never repeats execution or a click with uncertain outcome. A fixture exercises production JS against documented DOM doubles.

The app-side custom tool catalog lists only locally installed Python tools whose exact source digest has been opted in, excluding the service replacement. The chat protocol adds list_tools, request_tool and tool_result. Each execution and result release needs separate on-device approval. Requests and results are session-local; they are lost on restart and never automatically replayed. Python remains trusted in-process code, not a per-tool OS sandbox. The embedded MCP server's tools/list transport is unchanged; direct dynamic MCP discovery is outstanding. Full terminal, native helper repair, independent transactional updater and other recorded gaps remain outstanding. No stubs added.

## Device panel recovery

Replace the indirect Connect ribbon event and competing sheet with a directly bound native overlay, preserving the mounted chat. Add visible monitor status for authorization, WebView loading, capture results and errors. Regression fixture checks opening and closing twice. This does not establish the actual physical-device root cause or prove automatic capture works on the installed build.

## Folder picker independent of protected reader

The Device Permissions folder selection now uses a standard Files grant and explicit confirmation, not the bundled helper. Default Documents/AI Files and local app-container browsing remain available even when protected reader launch returns EPERM. The protected reader retains its real failure message and separate diagnostics. This is not a repair of the operating system's rejection of a privileged process, and does not grant root access. The selected folder continues to use the existing scoped MCP/WebDAV mount and local write review. Physical-device selection and access are unverified.

## Rebuild-saving increment

Local recovery and device tests are available under Settings. Native verification exercises the real existing runtime, isolated receipt checks, provider configuration, installed tool syntax, and optional protected reader diagnostics. Reports are exportable and the last snapshot is retained for build comparison. Provider Send settings are data only, limited to simple exact button identifiers, size and readiness timeout; configuration changes are validated, atomically replaced and reversible. A manual bundled companion recovery preserves the previous installed source and restarts services. This is not automatic transactional activation or a Python package installer. The Python support archive is cached and SHA-256 checked on every extraction. A shared preflight script is usable on macOS and candidate Linux environments; Linux support requires verification. No arbitrary downloaded JS or new executable privileges are introduced. No new stubs.

The IPA workflow now gates macOS on a separate Linux job for Python loopback service and JavaScript composer fixtures. Those fixtures are not duplicated on macOS. The macOS job retains C and Swift checks; simulator tests retain the complete suite. Portable failures update the same PR diagnostic comment and fail the job normally; the archive job does not run after a failed preflight. Linux execution is not yet verified. Run `bash Tests/preflight.sh portable` on Linux or `bash Tests/preflight.sh` on macOS locally if desired.

## Send calibration

Connect & Test → Calibrate Send button inspects the mounted authorized conversation without reading message or draft contents or clicking controls. The user chooses an exact identity (test ID, ID or accessibility label); a second live probe must resolve the same unique visible control before atomic replacement. Explicit nearby matching is restricted to exact button identities within a bounded region adjacent to the composer and its viewport, with existing composer/attachment/conversation/draft safeguards retained. No default global click fallback. Old provider settings decode with optional new fields; prior settings remain recoverable. Fixture DOM doubles are documented and do not represent physical-device verification. The trace's missing-or-ambiguous stage alone does not prove which control is correct. No code injection from configuration, no remote calibration, no monkey patching.

## Mobile composer structure calibration

The Dec 5 2026 local source capture (CSS files 8b3f75ee0d89, f900bdd535da, ec27ff7f5ddb) contains data-composer-input, body, trailing-controls, floating-surface, layout, attachments and dictation markers. Use recognized composer ancestors and trailing regions, require unique editor and Send candidates, reject dictation controls, retain all enclosing attachment checks. The calibration report includes bounded ancestor tag/ID/test-ID and marker metadata, not outer HTML or input contents. Select a live input identity or known ancestor kind; revalidate before saving. No CSS capture proves the actual installed button identity. Fixtures use documented DOM doubles, not a live device. Export structure from Connect & Test; integration with the separate Developer source ZIP exporter is not yet implemented. No new privileges or monkey patching.
