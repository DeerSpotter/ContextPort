import hashlib
import hmac
import http.client
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


class PackagedHelper(unittest.TestCase):
    def test_packages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            subprocess.run([sys.executable, "ios-mcp/build_packages.py", tmp], check=True)
            packages = sorted(root.glob("*.deb"))
            self.assertEqual(len(packages), 2)
            for package in packages:
                subprocess.run(["dpkg-deb", "-x", package, tmp], check=True)
                prefix = "var/jb/" if "Rootless" in package.name else ""
                folder = root / prefix / "usr/share/contextport-ios-mcp"
                executable = folder / "ContextPortHelper"
                config = plistlib.loads(next(folder.glob("*.plist")).read_bytes())
                self.assertEqual(config["ProgramArguments"][-1], "/" + str(executable.relative_to(root)))
                self.assertEqual(executable.read_bytes(), (root / "helpers/ContextPortHelper").read_bytes())
                command = [sys.executable, "-I", str(executable)]
                key = subprocess.check_output(command + ["pair"]).strip()
                self.assertEqual(len(key), 64)
                process = subprocess.Popen(command)
                try:
                    for attempt in range(50):
                        client = http.client.HTTPConnection("127.0.0.1", 8092, timeout=3)
                        try:
                            client.connect()
                            client.close()
                            break
                        except ConnectionRefusedError:
                            time.sleep(.04)
                    self.assertIsNone(process.poll())
                    def signed(method, path):
                        stamp, nonce = str(int(time.time())), str(uuid.uuid4())
                        message = "\n".join([method, path, stamp, nonce]).encode()
                        mac = hmac.new(key, message, hashlib.sha256).hexdigest()
                        return {"Authorization": "ContextPort " + ".".join([stamp, nonce, mac]),
                                "Accept": "application/json"}
                    def request(method, path, headers, expected):
                        client.request(method, path, headers=headers)
                        response = client.getresponse()
                        body = response.read()
                        client.close()
                        self.assertEqual(response.status, expected, body[:200])
                        return body
                    headers = signed("PROPFIND", "/")
                    self.assertIn("items", json.loads(request("PROPFIND", "/", headers, 200)))
                    request("PROPFIND", "/", headers, 401)
                    path = str(executable)
                    self.assertEqual(request("GET", path, signed("GET", path), 200), executable.read_bytes())
                    request("GET", path, {}, 401)
                finally:
                    process.terminate()
                    process.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
