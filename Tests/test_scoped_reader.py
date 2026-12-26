"""Exercise the production descriptor sender without requiring iOS persona APIs."""
import array
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest


class ScopedReader(unittest.TestCase):
    def test_descriptor_transfer(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            folder = base / "shared"
            folder.mkdir()
            (folder / "file").write_bytes(b"sample")
            (folder / "link").symlink_to(base)
            binary = base / "reader"
            include = Path(__file__).resolve().parents[1] / "ios-mcp/native"
            subprocess.run(["cc", "-I", str(include), "-x", "c", "-", "-o", str(binary)],
                           input=b'#include "ScopedReader.h"\nint main(int argc,char **argv){return sendScopedFile(argv[1]);}', check=True)
            root = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            try:
                for path in ["/", "/file", "/../reader", "/link/reader"]:
                    left, right = socket.socketpair()
                    with left, right:
                        result = subprocess.run([str(binary), path], stdin=root, stdout=right)
                        if path not in ("/", "/file"):
                            self.assertNotEqual(result.returncode, 0)
                            continue
                        result.check_returncode()
                        left.settimeout(2)
                        _, controls, _, _ = left.recvmsg(1, socket.CMSG_SPACE(4))
                        level, kind, data = controls[0]
                        self.assertEqual((level, kind), (socket.SOL_SOCKET, socket.SCM_RIGHTS))
                        fd = array.array("i", data)[0]
                        try:
                            if path == "/":
                                self.assertIn("file", os.listdir(fd))
                            else:
                                self.assertEqual(os.read(fd, 6), b"sample")
                        finally:
                            os.close(fd)
            finally:
                os.close(root)


if __name__ == "__main__":
    unittest.main()
