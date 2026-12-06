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
            mount("second")
            tool("read_chunk", "a b", fail=True)
            self.assertIn("ok", runtime_tools.invoke("", "mount", "-1", ""))
            request("GET", "/shared/a%20b", status=403)


if __name__ == "__main__":
    unittest.main()
