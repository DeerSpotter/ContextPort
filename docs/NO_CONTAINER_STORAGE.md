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

The ChatGPT web view stays attached while the system keyboard layout
guide adjusts its bottom edge. After keyboard dismissal or a return to
the chat tab, ContextPort compares the visible page and the thread footer
to the available native height. A centered home composer, pinch zoom and
unsent drafts do not count as a keyboard gap.

The app links the system WebKit, JavaScriptCore and SafariServices frameworks.
JavaScriptCore checks the syntax of the bundled ChatGPTModules.js resource
once. WebKit runs it in the isolated client world at document start.
On engines without modulepreload support, it warms the HTTP cache from
the page's own same-origin module hints under /cdn/assets/. Requests are
deduplicated with at most four in flight. WebKit handles imports and
execution. The loader never evaluates downloaded text or replaces page APIs.

Script error events remain observable after Send and across in-page
navigation. A failed module gets one cache refill per URL per document.
A successful download alone cannot mark a broken document healthy. Two
matching checks of a failed import can stage a fresh document if the
turn and draft guards allow it. A failed speculative preload by itself
does not trigger replacement. Dev shows module counts and failures without
query strings. Packaging verifies the loader contents and framework links.

The foreground tab checks the page independently of the command watcher.
It checks animation frames during reply generation as well as after load.
Two matching checks at least two seconds apart can trigger one recovery
for a stalled display. Blank pages and empty saved conversations get at
least four seconds. An ordinary pending reply gets at least 20 seconds.
If WebKit stops answering altogether, automatic recovery from the timeout
requires a previously observed pending prompt on the same saved URL with
no intervening touch, keyboard input or upload. The check retains only
structural state and an identifier. It collects no message or draft text.

Refresh keeps the current view attached and stages another view with the
same profile data store. The replacement needs a usable input, two animation
frames and visible content on the requested conversation route. A pending
turn also requires a finished answer for the same prompt. The accepted
prompt ID takes precedence over a temporary row key. A completed blank
document gets one more GET after clearing only ChatGPT and OAISTatic HTTP
caches. A saved page still showing only the matching prompt gets one more
GET after four seconds. Recovery never resubmits a message. Refresh shows
progress and can be cancelled. A failure keeps the current page and offers
a native retry.

The simulator suite uses loopback HTTPS and a simulated storage mode. The
module test selects the legacy preload path even on newer WebKit, returns
HTTP 503 for a reply script after Send, and requires the recovered module
to render the saved answer after exactly one message submission. Its
keyboard test uses the software keyboard and a test page that intentionally
leaves the footer at keyboard height after Send. It checks that opening and
closing Settings, recovering the saved response, operating the web menu
and sending a follow-up restore the input at the original height. Other
cases cover a stalled sidebar selection, cancellation, streamed replies,
unsent drafts, older replies, blank documents and HTTP errors. A physical
installation is needed to verify no-container access and authenticated
ChatGPT responses on the device.

The source contract is not proof of device access. After installation, verify
that diagnostics report the no-container entitlement and a passed storage
read/write probe. Then submit a harmless reviewed terminal command and confirm
that the helper starts and returns output. An EPERM still describes only the
operation the OS denied; it does not identify the underlying policy by itself.
