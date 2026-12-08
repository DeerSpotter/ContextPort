# Installation and file attributes

Reviewed user-supplied Filza_5.0.1_b6.ipa (SHA-256 f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8): the main executable, Fish executable and native helper each carry separate Mach-O signatures. Filza's standard edition uses a no-container configuration. TIGI Software also publishes a TrollStore edition retaining its own container: https://www.tigisoftware.com/default/?p=439.

ContextPort deliberately retains its own data container. Do not replace its bundle identity or wholesale copy unrelated private entitlements from Filza. The existing privileged build already has its own signing policy and archive checks. Install the privileged ContextPort IPA using the installed TrollStore app, not ordinary IPA sideloading. See https://github.com/opa334/TrollStore for official installation and registration documentation. If registrations are lost after an icon cache reload, use TrollStore's existing persistence helper to refresh them. Preserve application data and do not uninstall as a troubleshooting default.

A signature embedded in an archive is not proof of active runtime permissions. The Fish executable is imported after application installation; it is therefore not processed as part of ContextPort's IPA installation. That remains an unresolved reason native execution may be denied. No change to signing or privilege escalation is made in this revision. Test actual shell launch, process identity, and local accessible file metadata before asserting parity.

Workspace → Files → folder or file Properties shows POSIX metadata, owner/group names where available, numeric IDs, octal and symbolic mode, file type, size, modified time and inode. Device Permissions also permits exact-path inspection and can disable attribute changes. The file editor links to the same view.

Edits require the explicit local review of old/new mode and owner/group IDs. A held descriptor and identity/metadata comparison reject changed targets. Only one regular file or directory is edited, using fchown/fchmod and read-back verification under ordinary app permissions. Symlinks, special files, root and recursive changes are excluded. No remote MCP/WebDAV or elevated helper route is added. Ownership and mode updates cannot be atomic together; errors report partial changes and reload actual attributes. A file without readable descriptor access may remain view-only. Special bits are shown and explicitly reviewed. ACLs, extended attributes and filesystem flags are not edited by this screen.

No new IPA build triggered. Xcode/device verification pending.

## Expanded metadata

Properties additionally shows creation/access times, hard-link count, effective process identity and raw filesystem flags. The four ordinary user flags (nodump, immutable, append-only, hidden) can be edited through the same reviewed, descriptor-based operation. Other flags are preserved, and partial changes are reported. Extended attributes can be enumerated and inspected as Base64 without truncation up to 64 KiB per value. The local editor permits explicit reviewed writes and removals of user-defined user.* or com.contextport.* attributes; system-managed attributes remain inspectable, not writable. File ACL editing is not implemented: public iOS SDK availability and target support remain unverified. Batch/recursive changes remain separate work; no attempt to bypass OS permissions.

A pre-install packaging path now exists for the verified user-supplied Fish runtime. The ordinary build does not contain the user's source archive unless it is provided to the build machine. No entitlements changed.
