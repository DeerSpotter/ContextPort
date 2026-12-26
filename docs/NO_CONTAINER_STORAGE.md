# No-container app storage

ContextPort is signed with \`com.apple.private.security.no-container=true\` and
without \`com.apple.private.security.container-required\`. Its terminal and
protected-reader executables already request no-container signing; the main
application must use the same model.

Persistent app data is stored under the mobile user's dedicated roots:

- \`/var/mobile/Library/Application Support/ContextPort\`
- \`/var/mobile/Documents/ContextPort\`
- \`/var/mobile/Library/Caches/ContextPort\`

The app prepares those directories with owner-only permissions before creating
its managers. At first launch after the entitlement change, it scans container
metadata for only the original and rootless ContextPort bundle identifiers.
It merges the old container's Application Support and Documents trees without
overwriting destination files or deleting source files, skips symlinks and
special files, and imports missing keys from the old app preference plist.
The migration status is written to \`ContainerMigration-v1.json\` and included
in Installed Capabilities diagnostics. Incomplete migrations retry at the next
launch. File or directory-count safety limits are reported in that status.

App-managed temporary files now use the ContextPort cache root. Keychain
groups are unchanged for the IPA; the rootless package continues to use its
separate bundle and keychain identity.

The primary ChatGPT profile uses WebKit's default persistent data store.
ContextPort checkpoints the last eligible URL when Restore Last Chat is
enabled. WebKit owns cookies and origin data. ContextPort neither replays old
primary snapshots nor serializes the whole primary origin after each load.
Additional saved profiles use isolated nonpersistent stores with vault
restoration. Guest profiles use a nonpersistent store without a vault.
The Memory tab stores user-saved context independently of website data.

Manual refresh stages an attached WebView using the same profile data store.
The existing page stays in the session pool until the new page has a usable
composer and, for saved chat URLs, a rendered turn in that conversation.
A completed blank page can trigger one more GET after clearing only the
ChatGPT and OAISTatic HTTP caches. No POST is replayed. A failed refresh
keeps the original page and shows a native error.

The simulator regression uses a loopback HTTPS origin and an injected mode
flag. It exercises the WebView handoff, stalled response, blank page, and
error paths. Only a physical installation can verify no-container access
and an authenticated ChatGPT response on the device.

The source contract is not proof of device access. After installation, verify
that diagnostics report the no-container entitlement and a passed storage
read/write probe. Then submit a harmless reviewed terminal command and confirm
that the helper starts and returns output. An EPERM still describes only the
operation the OS denied; it does not identify the underlying policy by itself.
