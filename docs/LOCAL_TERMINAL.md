# Local terminal

Server → Terminal offers Fish, sh, zsh and Python. Fish is the default for new local commands. It uses the verified packaged or locally imported runtime and its utilities. The interactive Fish screen uses a PTY and a signed session launcher that claims the controlling terminal before executing Fish.

For a requested chat command, send terminal_propose with tool set to fish, sh or zsh, an absolute path and the exact command as text. Omitting tool preserves sh compatibility. The local prompt shows the interpreter, directory and command. Approval includes returning output. There is no chat Python interpreter option.

Commands spawn directly with ordinary app permissions. Only a failed launch can advance to another path for the same interpreter. Once a process starts its exit status is final. Output is capped at 64 KiB and the timeout is 20 seconds. Exit 125 indicates a directory setup failure or a command returning that status. An iOS spawn denial remains visible with the attempted path and errno.

Python remains local and uses the embedded interpreter. Long-running Python may require restarting the app.

## Local sudo credential storage

Server → Sudo Credentials allows entering and replacing a sudo password using secure fields. The generic-password Keychain item uses a device-only, passcode-set protection class with device-passcode access control, and is not synchronized. The password can be viewed locally after device authentication and is cleared from view after 15 seconds, on leaving the screen, or when the app backgrounds. Delete removes the Keychain item. Keychain failures display their real OSStatus; no plaintext fallback is used.

This is local credential storage, not a sudo execution backend. Neither the shell runner, AI tools, WebView, MCP, WebDAV, nor extensions are given a credential retrieval API. No sudoers or device permissions are changed. A jailbroken OS and trusted in-process code weaken the security boundary; the feature is not a guarantee against a compromised device. Keychain persistence across IPA updates depends on retaining the app's signing identity/access group and a configured device passcode.

Physical-device verification: save a disposable password, unlock using the device passcode, confirm the view clears, replace it, then delete it and confirm unlock reports item-not-found. Check persistence after a same-identity IPA update. Do not use a real password in CI or chat. Existing EPERM from native shell launch is independent and remains unresolved.
