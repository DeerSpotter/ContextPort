import http.client
import json
import pathlib
import sys
import tempfile
import threading
import unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ios-mcp"))
import file_service


class DeviceDAV(unittest.TestCase):
    def test_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            folder = root / "shared"
            folder.mkdir()
            (folder / "a b").write_bytes(b"sample")
            config = root / "config"
            config.write_text(json.dumps({str(folder): "read"}))
            (folder / "link").symlink_to(config)
            token = "x" * 32
            with file_service.create_server(token, config) as server:
                worker = threading.Thread(target=server.serve_forever)
                worker.start()
                try:
                    def request(method, path, status, secret=token):
                        client = http.client.HTTPConnection("127.0.0.1", 8091, timeout=3)
                        client.request(method, str(path), headers={"Authorization": "Bearer " + secret})
                        response = client.getresponse()
                        data = response.read()
                        client.close()
                        self.assertEqual(response.status, status, data)
                        return data
                    request("PROPFIND", "/", 401, "bad")
                    request("PROPFIND", "/", 207)
                    self.assertIn(b"a%20b", request("PROPFIND", folder, 207))
                    self.assertEqual(request("GET", folder / "a%20b", 200), b"sample")
                    request("GET", config, 403)
                    request("GET", folder / "link", 403)
                    request("GET", folder / "%2e%2e/config", 403)
                    server.grants = {(): "read"}
                    request("PROPFIND", "/", 207)
                finally:
                    server.shutdown()
                    worker.join()


if __name__ == "__main__":
    unittest.main()
