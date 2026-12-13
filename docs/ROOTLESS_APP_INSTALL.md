# Rootless Applications package

The source workflow publishes the regular IPA plus a rootless DEB named ContextPort Rootless. Package ID `com.deerspotter.contextport` remains stable to upgrade the earlier experimental DEB. App identity is separate from the regular IPA:

| Property | Regular IPA | Rootless DEB |
| --- | --- | --- |
| Display name | ContextPort | ContextPort Rootless |
| Bundle ID | com.deerspotter.ChatGPTWebView | com.deerspotter.ChatGPTWebView.rootless |
| Install path | Installer-managed | /var/jb/Applications/ContextPortRootless.app |
| OAuth callback | com.deerspotter.contextport.oauth:/callback | com.deerspotter.contextport.rootless.oauth:/callback |

The packaging step reuses the finished application and re-signs the outer bundle with the existing signing policy, remapping app identity values only. It signs unsigned bundled Mach-O files and frameworks with ordinary ad-hoc signatures before sealing the outer bundle, preserves valid existing signatures, and rejects invalid existing signatures with their diagnostic. It does not grant additional privileges, change sudo policy, or add a privileged daemon. App registration uses the normal package-manager uicache scripts. The original IPA is not changed by this step.

Each edition has separate application preferences, data and identity-specific keychain groups. No existing session or credentials are copied. OAuth public-client registrations may need the new callback. Do not enable competing local server listeners on the same port in both apps. Existing data from the original app is not migrated. If the previous experimental DEB was installed with the original IPA's bundle ID, its stale app registration may require repair; this change does not automatically remove or modify the IPA.

Build 592 failed unpacking on dpkg 1.22.6 with `unsupported PAX tar header type 'x'`. Both tar members now use GNU tar format, with whole-second timestamps, preserving long names. The corrected package installed. Build 593 confirmed the independent rootless bundle identifier and executable path, but crashed before application initialization: DYLD could not load `@rpath/Python.framework/Python` because the mapped file had no cdhash (unsigned code). The IPA installer signing assumption was inappropriate for the rootless DEB. The DEB packaging step now signs unsigned embedded native code first, verifies all discovered Mach-O files and framework bundles, then signs the outer app. Failures surface in the existing CI diagnostic comment. The original IPA is not modified. Successful signing on the build runner is not proof of device launch or subprocess execution; both still require device verification.

## Follow-up signing correction

Run 49124133708 failed at `NativeFish/bin/cat`: `codesign --verify --strict` returned `code object is not signed at all` even though display found a CodeDirectory. These source binaries have incomplete signatures. Only in the separate rootless staging bundle, verify such a Fish file against the reviewed runtime source manifest, replace the incomplete signature with an ordinary ad-hoc signature (do not import its private entitlements), and require strict verification. Preserve the original Fish source manifest and record before/after hashes for repaired standalone files in `rootless-signing-manifest.json`. Unexpected damaged or unclassified signatures still fail the build, with actual codesign diagnostic lines prefixed for the PR reporter. This does not change the regular IPA. Rootless launch and shell capability still require device verification.
