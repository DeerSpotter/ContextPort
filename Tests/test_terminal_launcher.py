"""Exercise the production session launcher with a real controlling PTY."""
import errno
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time

with tempfile.TemporaryDirectory() as temp:
    launcher = Path(temp) / "launcher"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror",
                    "ios-mcp/native/TerminalLauncher.c", "-o", launcher],
                   check=True, timeout=30)
    folder = Path(temp) / "directory with spaces"
    folder.mkdir()

    def launch(directory, shell, arguments=(), input_line=None):
        master, slave = os.openpty()
        proc = None
        output = bytearray()
        sent = input_line is None
        try:
            env = os.environ.copy()
            env.pop("ENV", None)
            env.pop("BASH_ENV", None)
            proc = subprocess.Popen([launcher, directory, shell, *arguments],
                                    stdin=slave, stdout=slave, stderr=slave,
                                    close_fds=True, env=env)
            os.close(slave)
            slave = -1
            deadline = time.monotonic() + 10
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"PTY session timed out: {bytes(output)!r}")
                readable, _, _ = select.select([master], [], [], remaining)
                if not readable:
                    raise TimeoutError(f"PTY session timed out: {bytes(output)!r}")
                try:
                    chunk = os.read(master, 8192)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                output.extend(chunk)
                # The shell emits this after startup and immediately before reading.
                if not sent and b"CP_PTY_READY" in output:
                    os.write(master, input_line + b"\n")
                    sent = True
            status = proc.wait(timeout=max(0.1, deadline - time.monotonic()))
            assert sent, (status, bytes(output))
            return status, bytes(output)
        finally:
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)
            if slave >= 0:
                os.close(slave)
            os.close(master)

    script = ('printf "CP_PTY_READY\\n"; IFS= read -r value || exit 2; '
              'test "$value" = contextport && test -t 0 && test -t 1 && '
              'test -t 2 && pwd -P >/dev/tty && exit 42; exit 1')
    code, output = launch(folder, "/bin/sh", ("-i", "-c", script), b"contextport")
    assert code == 42 and os.fsencode(folder.resolve()) in output, (code, output)
    code, output = launch(folder, "/missing/contextport-shell")
    assert code == 127 and b"errno 2" in output, (code, output)
    code, output = launch(folder / "missing", "/bin/sh")
    assert code == 127 and b"chdir" in output, (code, output)
print("Terminal session, controlling tty, working directory and launch errors passed.")
