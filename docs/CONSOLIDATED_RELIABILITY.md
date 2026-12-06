# Consolidated reliability increment

This increment preserves the current embedded MCP/WebDAV service and TrollStore signing configuration. It adds persistent request receipts before execution, prevents automatic replay after interruption, recognizes manually submitted GF_COMPLETE IDs, keeps the foreground monitor alive during manual scans, identifies the exact packaged commit/build, exposes service restart and receipt recovery, and allows local Python editing and catalog export. Existing approved Python imports and rollback remain available.

Receipt records contain request keys, operation names, timestamps and phases, not file results. A claimed operation may have been interrupted before completion: inspect chat and pending approvals before issuing a new ID. The ledger fails closed if its storage is inaccessible or corrupt. It does not guarantee exactly-once network delivery. No new privileged executor, remote arbitrary code invocation, or signing changes are introduced.

Outstanding work: full dynamic MCP custom-tool invocation with per-tool approval, native terminal/process execution, unified filesystem backend, event-driven capture beyond polling, transfer retries, transactional extension health checks, full update manager, LAN TLS, native helper on-device diagnosis, multi-provider adapters and physical-device tests. No new stubs.
