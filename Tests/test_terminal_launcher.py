"""Exercise the production session launcher with a real controlling PTY."""
import os
from pathlib import Path
import signal
import select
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
        proc = None
        try:
            proc = subprocess.Popen([launcher, directory, shell], stdin=slave,
                                    stdout=slave, stderr=slave, close_fds=True)
            # Wait for the launched shell to acquire the PTY before sending input.
            # TIOCSCTTY can flush input written during the launcher startup race.
            readable, _, _ = select.select([master], [], [], 5)
            if not readable:
                raise AssertionError("launched shell did not become interactive on the PTY")
            output = bytearray(os.read(master, 8192))
            if command:
                os.write(master, command.encode() + b"\n")
            status = proc.wait(timeout=5)
            readable, _, _ = select.select([master], [], [], 1)
            if readable:
                try:
                    output.extend(os.read(master, 8192))
                except OSError:
                    pass
            return status, bytes(output)
        finally:
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=1)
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
