"""Test local approval handoff using a descriptor fixture in place of the iOS reader."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios-mcp"))
import file_service


class DeviceClaim(unittest.TestCase):
    def test_single_use(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            target = folder / "file"
            target.write_text("unchanged")
            config = folder / "grants"
            config.write_text("{}")
            with file_service.create_server("x" * 64, config, port=0) as server:
                def fixture(root, path):
                    return file_service.relative_open(root, path.strip("/").split("/"))

                root = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    server.mount(root, "scope", fixture)
                finally:
                    os.close(root)
                ticket = server.propose("file", "proposed")["id"]
                preview = server.review("preview", "", "scope")
                st = target.stat()
                self.assertEqual(json.loads(preview)["identity"],
                                 f"{st.st_dev & 0xffffffff}:{st.st_ino}:{st.st_mtime_ns}:{st.st_ctime_ns}:{st.st_mode}")
                with self.assertRaises(PermissionError):
                    server.review("claim_device", "wrong", "scope")
                with self.assertRaises(PermissionError):
                    server.review("claim_device", ticket, "revoked")
                self.assertEqual(server.review("claim_device", ticket, "scope"), preview)
                self.assertEqual(server.review("claim_device", ticket, "scope"), "{}")
                self.assertEqual(target.read_text(), "unchanged")
                ticket = server.propose("new", "contents")["id"]
                self.assertEqual(json.loads(server.review("claim_device", ticket, "scope"))["identity"], "new")


if __name__ == "__main__":
    unittest.main()
