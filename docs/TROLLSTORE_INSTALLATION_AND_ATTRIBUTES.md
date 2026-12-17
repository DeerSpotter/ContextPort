# Installation and file attributes

## TrollStore and terminal
The uploaded Antoine, AppsDump3, CocoaTop, Filza and Immortalizer IPAs all carry entitlement blobs in their main Mach-O signatures. Their shared platform-app/no-container pattern is separate from Unix UID 0; private process, logging and filesystem APIs still require matching entitlements on the executable that calls them. Filza's standard edition uses a no-container configuration; TIGI Software also publishes a container edition: https://www.tigisoftware.com/default/?p=439.

ContextPort keeps its data container and bundle identity so WebKit sessions, settings and credentials retain their current storage location. The privileged app signing profile now includes the missing CocoaTop process-inspection entitlements and Antoine's administrative/diagnostic logging entitlements. The helper remains separately signed with its own filesystem profile; entitlements are executable-specific and are not inherited by child processes. The Installed Capabilities screen now reads the actual main-app signing entitlements for filesystem, process, network and log access. Use the installed TrollStore app for the privileged IPA; see https://github.com/opa334/TrollStore for installation/registration. The existing persistence helper can refresh registrations. Do not uninstall as a troubleshooting default.

The IPA packaging step now signs and strictly verifies embedded Mach-O code, including Python.framework and native extension modules, before signing the main app with its configured entitlements. The IPA contains an ipa-signing-manifest.json with before/after hashes for each embedded Mach-O file or framework bundle that needed signing or signature repair. The packaging verifier checks those hashes. The rootless package reuses valid inner signatures and signs its distinct outer app identity.

The pre-install Fish packaging route accepts the user's exact reviewed archive via CONTEXTPORT_FISH_SOURCE_IPA on the build machine. See NATIVE_FISH_TERMINAL.md. It verifies the input and copies the original signed command executables and support files before IPA creation. Ordinary hosted CI does not have that private input and therefore retains the local import path. A valid code signature establishes signed code and entitlements, not effective UID 0; runtime checks must report actual process identity and OS errors.

## Local file properties
Workspace → Files → Properties; also available in Device Permissions by exact path and in the file editor. Shows type, size, creation/modification/access times, hard-link count, inode, owner/group names and numeric IDs, octal and symbolic permissions, effective process identity, and raw flags. Local attribute editing can be disabled in Device Permissions.

Single-item edits use an exact reviewed descriptor and metadata comparison. Regular files and directories only; no root, symlinks, special files, remote chat/MCP operations, or elevated helper. Supports mode including special bits, UID/GID, and ordinary user flags (nodump, immutable, append-only, hidden). System flags are preserved. Reports partial changes and verifies actual attributes after applying.

Extended attributes: enumerate and inspect Base64 values up to 64 KiB. Explicit reviewed creation/replacement/removal of user-defined user.* and com.contextport.* attributes only. OS-managed metadata is not edited. The OS can reject an operation.

Batch permissions: a selected directory, capped at 200 visited objects; reject an incomplete traversal; exclude links/special objects, cross-filesystem descendants and hard-linked regular files. Exact reviewed item-by-item mode/owner/group plan; separate modes for regular files and directories, existing special bits/flags preserved. Descendants first; per-item verified results and failures. No atomic transaction across items.

ACL editing is not implemented: public iOS SDK support and device availability have not been established. No unrestricted root access or privilege change is claimed. Device-level compilation, PTY launch and metadata operation verification remain pending. No new build triggered.
