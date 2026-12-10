"""Exercise the production session launcher with a real controlling PTY."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile

signal.alarm(15)
with tempfile.TemporaryDirectory() as temp:
    launcher = Path(temp) / "launcher"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror",
                    "ios-mcp/native/TerminalLauncher.c", "-o", launcher], check=True)
    folder = Path(temp) / "directory with spaces"
    folder.mkdir()

    def launch(directory, shell, command=None):
        master, slave = os.openpty()
        try:
            proc = subprocess.Popen([launcher, directory, shell], stdin=slave,
                                    stdout=slave, stderr=slave, close_fds=True)
            if command:
                os.write(master, command.encode() + b"\n")
            status = proc.wait(timeout=5)
            output = os.read(master, 8192)
            return status, output
        finally:
            os.close(slave)
            os.close(master)

    code, output = launch(folder, "/bin/sh",
        'test -t 0 && test -t 1 && test -t 2 && pwd >/dev/tty && exit 42; exit 1')
    assert code == 42 and os.fsencode(folder.resolve()) in output, (code, output)
    code, output = launch(folder, "/missing/contextport-shell")
    assert code == 127 and b"errno 2" in output, (code, output)
    code, output = launch(folder / "missing", "/bin/sh")
    assert code == 127 and b"chdir" in output, (code, output)
print("Terminal session, controlling tty, working directory and launch errors passed.")
