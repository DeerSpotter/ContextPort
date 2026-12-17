import http.client
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

root = Path(__file__).resolve().parents[1] / "ios-mcp"
sys.path.insert(0, str(root))
import runtime_tools


class EmbeddedShare(unittest.TestCase):
    def test_watched_tool_contract(self):
        # Exercise the real runtime with a documented native callback double.
        events = []
        def capture(request_id, message):
            events.append((request_id, message))
        import runpy
        invoke = runpy.run_path(str(root / "runtime_tools.py"),
                                init_globals={"native_progress": capture})["invoke"]
        self.assertEqual(invoke("def main(text):\n    return text", "run_watched", "legacy", "one"), {"ok": "legacy"})
        source = "def main(text, progress):\n    progress('Processing')\n    return text.upper()"
        self.assertEqual(invoke(source, "run_watched", "hello", "two"), {"ok": "HELLO"})
        self.assertEqual(events, [("two", "Processing")])
        self.assertEqual(invoke(source, "run", "local", ""), {"ok": "LOCAL"})
        self.assertIn("ValueError", invoke("def main(text, progress):\n    raise ValueError('actual failure')",
                                           "run_watched", "", "three")["error"])

    def test_package_import_and_module_validation(self):
        import runpy
        events = []
        invoke = runpy.run_path(str(root / "runtime_tools.py"),
                                init_globals={"native_progress": lambda request, message: events.append((request, message))})["invoke"]
        source = "from .helper import transform\ndef main(text, progress):\n    progress('Transforming')\n    return transform(text)"
        args = json.dumps({"modules": {"helper": "def transform(text):\n    return text[::-1]"}, "request_id": "pkg-one"})
        self.assertEqual(invoke(source, "run_package", "abc", args), {"ok": "cba"})
        self.assertEqual(events, [("pkg-one", "Transforming")])
        self.assertEqual(invoke("x = 1", "check_module", "", ""), {"ok": "Validated"})
        self.assertIn("SyntaxError", invoke("x =", "check_module", "", "")["error"])
        invalid = json.dumps({"modules": {"../escape": "x=1"}, "request_id": "pkg-two"})
        self.assertIn("Invalid dependency module name", invoke(source, "run_package", "abc", invalid)["error"])

    def test_live_share(self):
        token = "x" * 64
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "AI Files"
            folder.mkdir()
            (folder / "a b").write_bytes(b"hello")
            (folder / "binary").write_bytes(b"\0\xff")
            config = Path(tmp) / "grants.json"
            config.write_text("{}")
            (folder / "escape").symlink_to(config)
            result = runtime_tools.invoke((root / "file_service.py").read_text(), "service", token, str(config))
            self.assertIn("ok", result)
            self.addCleanup(runtime_tools.invoke, "", "stop_service", "", "")

            def mount(scope):
                fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    self.assertIn("ok", runtime_tools.invoke("", "mount", str(fd), scope))
                finally:
                    os.close(fd)

            def request(method, path, body=None, status=200):
                client = http.client.HTTPConnection("127.0.0.1", 8091, timeout=4)
                try:
                    client.request(method, path, body, {"Authorization": "Bearer " + token, "Depth": "1"})
                    response = client.getresponse()
                    data = response.read()
                    self.assertEqual(response.status, status, data)
                    return data
                finally:
                    client.close()

            def rpc(method, **params):
                payload = dict(jsonrpc="2.0", id=1, method=method, params=params)
                return json.loads(request("POST", "/mcp", json.dumps(payload)))["result"]

            def tool(name, path, fail=False, **extra):
                result = rpc("tools/call", name=name, arguments=dict(path=path, scope="first", **extra))
                self.assertEqual(bool(result.get("isError")), fail, result)
                if not fail:
                    return json.loads(result["content"][0]["text"])

            mount("first")
            self.assertIn("capabilities", rpc("initialize"))
            names = {item["name"] for item in rpc("tools/list")["tools"]}
            self.assertTrue({"list_files", "read_chunk"} <= names)
            self.assertNotIn("write_file", names)
            self.assertIn(b"/shared/a%20b", request("PROPFIND", "/shared/", status=207))
            self.assertEqual(request("GET", "/shared/a%20b"), b"hello")
            self.assertEqual(tool("list_files", ".", limit=1)["entries"], ["a b"])
            self.assertEqual(tool("list_files", ".", offset=1)["entries"], ["binary"])
            self.assertEqual(tool("read_chunk", "a b", offset=1, limit=2)["text"], "el")
            self.assertEqual(tool("read_chunk", "binary")["base64"], "AP8=")
            for path in ("escape", "../grants.json", "/etc/passwd"):
                tool("read_chunk", path, fail=True)
            request("GET", "/shared/escape", status=403)
            def review(action, ticket=""):
                return runtime_tools.invoke("", action, ticket, "first")

            pending = tool("request_write", "new.txt", text="approved contents")
            ticket = pending["id"]
            forbidden = rpc("tools/call", name="claim_device", arguments=dict(id=ticket))
            self.assertTrue(forbidden["isError"])
            self.assertFalse((folder / "new.txt").exists())
            self.assertEqual(json.loads(review("preview")["ok"])["text"], "approved contents")
            self.assertIn("error", review("approve", "wrong"))
            mount("first")
            self.assertIn("Saved", review("approve", ticket)["ok"])
            self.assertEqual((folder / "new.txt").read_text(), "approved contents")
            tool("request_write", "escape", text="invalid", fail=True)
            tool("request_write", "../outside", text="invalid", fail=True)
            ticket = json.loads(request("PUT", "/shared/new.txt", "replacement", status=202))["id"]
            self.assertEqual((folder / "new.txt").read_text(), "approved contents")
            self.assertIn("Saved", review("approve", ticket)["ok"])
            self.assertEqual((folder / "new.txt").read_text(), "replacement")
            ticket = tool("request_write", "new.txt", text="stale")["id"]
            (folder / "new.txt").write_text("changed independently")
            self.assertIn("error", review("approve", ticket))
            self.assertEqual(review("reject", ticket)["ok"], "Rejected")
            backups = Path(tmp) / "backups"
            backups.mkdir()
            tool("request_delete", "escape", fail=True)
            tool("request_delete", "../grants.json", fail=True)
            tool("request_delete", "missing", fail=True)
            ticket = tool("request_delete", "new.txt")["id"]
            self.assertTrue(json.loads(review("preview")["ok"])["deleting"])
            self.assertIn("error", review("approve", ticket))
            self.assertTrue((folder / "new.txt").exists())
            self.assertEqual(review("reject", ticket)["ok"], "Rejected")
            ticket = tool("request_delete", "new.txt")["id"]
            (folder / "new.txt").write_text("changed after deletion request")
            self.assertIn("error", runtime_tools.invoke(str(backups), "approve", ticket, "first"))
            self.assertTrue((folder / "new.txt").exists())
            review("reject", ticket)
            ticket = tool("request_delete", "new.txt")["id"]
            self.assertIn("Deleted", runtime_tools.invoke(str(backups), "approve", ticket, "first")["ok"])
            self.assertFalse((folder / "new.txt").exists())
            self.assertEqual([p.read_text() for p in backups.iterdir()], ["changed after deletion request"])
            ticket = tool("request_write", "revoked.txt", text="never saved")["id"]
            mount("second")
            self.assertEqual(review("approve", ticket)["ok"], "{}")
            self.assertFalse((folder / "revoked.txt").exists())
            tool("read_chunk", "a b", fail=True)
            self.assertIn("ok", runtime_tools.invoke("", "mount", "-1", ""))
            request("GET", "/shared/a%20b", status=403)


if __name__ == "__main__":
    unittest.main()
