# Installation and file attributes

## TrollStore and terminal
Reviewed user-supplied Filza_5.0.1_b6.ipa (SHA-256 f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8): the main executable, Fish executable and native helper have separate Mach-O signatures. Filza's standard edition uses a no-container configuration; TIGI Software also publishes a container edition: https://www.tigisoftware.com/default/?p=439.

ContextPort retains its own data container and bundle identity. The existing privileged packaging policy remains unchanged. Use the installed TrollStore app for the privileged IPA; see https://github.com/opa334/TrollStore for installation/registration. The existing persistence helper can refresh registrations. Do not uninstall as a troubleshooting default.

The pre-install Fish packaging route accepts the user's exact reviewed archive via CONTEXTPORT_FISH_SOURCE_IPA on the build machine. See NATIVE_FISH_TERMINAL.md. It verifies the input and copies the original signed command executables and support files before IPA creation. Ordinary hosted CI does not have that private input and therefore retains the local import path. Installed signatures are not evidence of effective UID or unrestricted access. PTY and native process launch remain subject to iOS.

## Local file properties
Workspace → Files → Properties; also available in Device Permissions by exact path and in the file editor. Shows type, size, creation/modification/access times, hard-link count, inode, owner/group names and numeric IDs, octal and symbolic permissions, effective process identity, and raw flags. Local attribute editing can be disabled in Device Permissions.

Single-item edits use an exact reviewed descriptor and metadata comparison. Regular files and directories only; no root, symlinks, special files, remote chat/MCP operations, or elevated helper. Supports mode including special bits, UID/GID, and ordinary user flags (nodump, immutable, append-only, hidden). System flags are preserved. Reports partial changes and verifies actual attributes after applying.

Extended attributes: enumerate and inspect Base64 values up to 64 KiB. Explicit reviewed creation/replacement/removal of user-defined user.* and com.contextport.* attributes only. OS-managed metadata is not edited. The OS can reject an operation.

Batch permissions: a selected directory, capped at 200 visited objects; reject an incomplete traversal; exclude links/special objects, cross-filesystem descendants and hard-linked regular files. Exact reviewed item-by-item mode/owner/group plan; separate modes for regular files and directories, existing special bits/flags preserved. Descendants first; per-item verified results and failures. No atomic transaction across items.

ACL editing is not implemented: public iOS SDK support and device availability have not been established. No unrestricted root access or privilege change is claimed. Device-level compilation, PTY launch and metadata operation verification remain pending. No new build triggered.
