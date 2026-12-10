# Local terminal

Server → Terminal offers Fish, sh, zsh and Python. Fish is the default for new local commands. It uses the verified packaged or locally imported runtime and its utilities. The interactive Fish screen uses a PTY and a signed session launcher that claims the controlling terminal before executing Fish.

For a requested chat command, send terminal_propose with tool set to fish, sh or zsh, an absolute path and the exact command as text. Omitting tool preserves sh compatibility. The local prompt shows the interpreter, directory and command. Approval includes returning output. There is no chat Python interpreter option.

Commands spawn directly with ordinary app permissions. Only a failed launch can advance to another path for the same interpreter. Once a process starts its exit status is final. Output is capped at 64 KiB and the timeout is 20 seconds. Exit 125 indicates a directory setup failure or a command returning that status. An iOS spawn denial remains visible with the attempted path and errno.

Python remains local and uses the embedded interpreter. Long-running Python may require restarting the app.
