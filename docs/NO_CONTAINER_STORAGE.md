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

## ChatGPT navigation and recovery

ContextPort uses WebKit's mobile user agent for ChatGPT. It prepares the
temporary-chat and mobile fallback query items before the first request.
Mobile fallback defaults on and respects an explicit off setting. A saved
conversation that returns to the home screen can open temporary chat only
if the home composer is still empty. The site controls its own history.

The foreground ChatGPT tab checks the rendered page independently of the
command watcher. This covers in-page navigation that never starts a new
document load. Two matching checks at least four seconds apart can trigger
one recovery attempt for a blank page, an empty saved conversation, or
stalled rendering. A pending saved message with a stable identifier gets
at least 20 seconds before a read-only check for the completed reply.
The check returns page state and a message identifier, without any message
or draft text.

Refresh stages an attached WebView using the same profile data store.
The replacement needs a usable input, two animation frames and, for saved
chat URLs, visible conversation content on the same route. A pending turn
also requires the matching user identifier and a completed answer. Drafts,
uploads, navigation and new touches protect the current page. A completed
blank document gets one more GET after clearing only ChatGPT and OAISTatic
HTTP caches. Recovery never resubmits a message. A failed refresh keeps
the original page open and offers a native retry.

The simulator suite uses a loopback HTTPS origin and a simulated storage
mode. It covers a stalled sidebar selection, subsequent taps, streamed
replies, unsent drafts, older replies, blank documents and HTTP errors.
Only a physical installation can verify no-container access and an
authenticated ChatGPT response on the device.

The source contract is not proof of device access. After installation, verify
that diagnostics report the no-container entitlement and a passed storage
read/write probe. Then submit a harmless reviewed terminal command and confirm
that the helper starts and returns output. An EPERM still describes only the
operation the OS denied; it does not identify the underlying policy by itself.
