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
separate bundle and keychain identity. When the app has no system-managed
data container, the ChatGPT primary profile now uses an isolated in-memory
WebKit store, like the other saved profiles. The existing Keychain cookie and
app browser-state vaults restore the session, while WebKit-owned caches and
databases are created for the running session. A login may be required if the
previous install did not save valid cookies; existing vault data is not
deleted. A container-backed install retains the default persistent WebKit store.

The source contract is not proof of device access. After installation, verify
that diagnostics report the no-container entitlement and a passed storage
read/write probe. Then submit a harmless reviewed terminal command and confirm
that the helper starts and returns output. An EPERM still describes only the
operation the OS denied; it does not identify the underlying policy by itself.
