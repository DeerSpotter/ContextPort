"""Exercise production single-file mutation code in an isolated temporary directory."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


def identity(path):
    st = path.stat()
    return f"{st.st_dev & 0xffffffff}:{st.st_ino}:{st.st_mtime_ns}:{st.st_ctime_ns}:{st.st_mode}"


class ReviewedChange(unittest.TestCase):
    def test_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            binary = folder / "change"
            subprocess.run(["cc", "-Wall", "-Werror", "-I", "ios-mcp/native", "-x", "c", "-", "-o", binary],
                input=b'#include "ReviewedChange.h"\nint main(int argc,char **argv){return cpApply(0,1,argv[1],atoi(argv[2]));}', check=True)
            parent = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            self.addCleanup(os.close, parent)

            def apply(name, expected, data=b"", delete=False, success=True):
                with tempfile.TemporaryFile() as payload:
                    payload.write(expected.encode() + b"\n" + data)
                    payload.seek(0)
                    result = subprocess.run([binary, name, str(int(delete))], stdin=parent, stdout=payload)
                self.assertEqual(result.returncode == 0, success, (name, result.returncode))

            target = folder / "example"
            apply("example", "new", b"original")
            apply("example", "new", b"collision", success=False)
            self.assertEqual(target.read_bytes(), b"original")
            target.chmod(0o640)
            first = identity(target)
            apply("example", first, b"updated")
            self.assertEqual(target.read_bytes(), b"updated")
            self.assertEqual(target.stat().st_mode & 0o777, 0o640)
            apply("example", first, delete=True, success=False)
            apply("../example", identity(target), success=False)
            (folder / "sym").symlink_to(target)
            apply("sym", identity(target), delete=True, success=False)
            os.link(target, folder / "hard")
            apply("example", identity(target), success=False)
            (folder / "hard").unlink()
            apply("example", identity(target), delete=True)
            self.assertFalse(target.exists())
            self.assertEqual(list(folder.glob(".contextport-*")), [])


if __name__ == "__main__":
    unittest.main()
