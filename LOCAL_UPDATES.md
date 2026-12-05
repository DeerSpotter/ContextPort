# Local updates

Open Tools or Settings → Device MCP → Local Updates & Tools. Import a trusted UTF-8 Python file from Files, inspect its source and confirm installation. The SHA-256 identifies the exact source. It does not authenticate the author. Python runs inside ContextPort and can access app data and the network. Never install unreviewed chat output.

Try examples/count_text.py. Run tools manually with text input and review the result before preparing a chat draft. Replace a tool by importing its filename again. Restore previous version swaps the last two versions. Tools share the interpreter, have no execution timeout, and should finish promptly. Restart after a hung tool. Tools do not run at launch.

Reserve file_service.py for complete companion replacements implementing start_embedded(token, grantsPath). Keep the loopback binding, token authentication and grant checks. Restart the app and start the companion after changing it. Restore bundled companion removes the override. Overrides persist across IPA upgrades. Validation checks Python syntax and entry point presence only.

Extra download extensions apply immediately. Native Swift, WebKit delegate changes, entitlements and compiled dependencies still require an IPA.
