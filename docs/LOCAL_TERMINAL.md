# Local terminal

Server → Terminal offers Fish, sh, zsh and Python. Fish is the default for new local commands. It uses the verified packaged or locally imported runtime and its utilities. The interactive Fish screen uses a PTY and a signed session launcher that claims the controlling terminal before executing Fish.

For a requested chat command, send terminal_propose with tool set to fish, sh or zsh, an absolute path and the exact command as text. Omitting tool preserves sh compatibility. The local prompt shows the interpreter, directory and command. Approval includes returning output. There is no chat Python interpreter option.

Commands spawn directly with ordinary app permissions. Only a failed launch can advance to another path for the same interpreter. Once a process starts its exit status is final. Output is capped at 64 KiB and the timeout is 20 seconds. Exit 125 indicates a directory setup failure or a command returning that status. An iOS spawn denial remains visible with the attempted path and errno.

Python remains local and uses the embedded interpreter. Long-running Python may require restarting the app.

## Local sudo credential storage

Server → Sudo Credentials allows entering and replacing a sudo password using secure fields. The generic-password Keychain item uses a device-only, passcode-set protection class with device-passcode access control, and is not synchronized. The password can be viewed locally after device authentication and is cleared from view after 15 seconds, on leaving the screen, or when the app backgrounds. Delete removes the Keychain item. Keychain failures display their real OSStatus; no plaintext fallback is used.

This is local credential storage, not a sudo execution backend. Neither the shell runner, AI tools, WebView, MCP, WebDAV, nor extensions are given a credential retrieval API. No sudoers or device permissions are changed. A jailbroken OS and trusted in-process code weaken the security boundary; the feature is not a guarantee against a compromised device. Keychain persistence across IPA updates depends on retaining the app's signing identity/access group and a configured device passcode.

Physical-device verification: save a disposable password, unlock using the device passcode, confirm the view clears, replace it, then delete it and confirm unlock reports item-not-found. Check persistence after a same-identity IPA update. Do not use a real password in CI or chat. Existing EPERM from native shell launch is independent and remains unresolved.

## Dopamine device ZSH (interactive)

Server → Terminal → Device ZSH → Start ZSH → Start opens an ordinary locally approved PTY session using the stable rootless path /var/jb/usr/bin/zsh and /var/jb/var/mobile as its working directory. The underlying randomized bootstrap path is resolved by the OS. Bundled Fish and the command runner/Python remain available. The existing native session launcher is reused; no additional privileged helper or entitlement is introduced.

After the shell prompt appears, the device owner can authenticate manually in the terminal using the OS-provided sudo. Run id to verify the actual shell UID and exit to leave the elevated shell. The app UID displayed above the terminal is not the shell UID. No password is automatically injected from the credential vault or exposed to chat. Shell launch errors distinguish shell access, PTY setup, spawn configuration, and launcher spawn; launcher exec errors are displayed in the terminal with their errno. A started launcher does not prove the shell started. If EPERM persists, collect the exact displayed stage; this implementation does not bypass iOS process permissions.

Device acceptance: select Device ZSH, start, verify pwd and id in the interactive terminal, verify manual sudo authentication and id, exit the elevated shell and stop the terminal. Confirm bundled Fish still starts. Compilation and on-device validation pending.
