# Local updates

Open Tools or Settings → Device MCP → Local Updates & Tools. Import a trusted UTF-8 Python file from Files, inspect its source and confirm installation. The SHA-256 identifies the exact source. It does not authenticate the author. Python runs inside ContextPort and can access app data and the network. Never install unreviewed chat output.

Try examples/count_text.py. Run tools manually with text input and review the result before preparing a chat draft. Replace a tool by importing its filename again. Restore previous version swaps the last two versions. Tools share the interpreter, have no execution timeout, and should finish promptly. Restart after a hung tool. Tools do not run at launch.

Reserve file_service.py for complete companion replacements implementing start_embedded(token, grantsPath). Keep the loopback binding, token authentication and grant checks. Restart the app and start the companion after changing it. Restore bundled companion removes the override. Overrides persist across IPA upgrades. Validation checks Python syntax and entry point presence only.

Extra download extensions apply immediately. Native Swift, WebKit delegate changes, entitlements and compiled dependencies still require an IPA.

Settings → Device Permissions controls installer handoff, exact file replacement, deletion and trusted Python extensions. Unset switches default on. Explicit off choices persist. Choose the receiving conversation separately. Package handoff requires a compatible external installer. Uninstall through the original manager. These switches do not grant root, constrain arbitrary trusted Python, or revoke previously shared files. Quit the app to stop running extensions. Backups contain private file contents and persist in Application Support. Export them before removing ContextPort. File replacement may change metadata and is unsuitable for signed bundles. Avoid paths another process can modify during the operation.

Automatic companion startup defaults on. ContextPort checks the authenticated sample when the app becomes active and retries startup once on connection refusal. Disable it in Device MCP and quit to stop automatic startup. Installed trusted companion replacements also run at startup when Python extensions are enabled. iOS suspension or termination interrupts service. The loopback listener does not register a remote chat connector. Diagnostic results remain local until shared.
