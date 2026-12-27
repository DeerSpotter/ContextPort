#!/usr/bin/env python3
"""Fail packaging if the actual app is missing a mandatory runtime resource."""
import plistlib
import subprocess
import sys
from pathlib import Path

app = Path(sys.argv[1])
required = [
    "ChatGPTModules.js",
    "Frameworks/Python.framework/Python",
    "runtime_tools.py",
    "helpers/ContextPortReader", "helpers/ContextPortTerminal",
    "helpers/ContextPortHelper", "helpers/file_service.py", "helpers/HELPER.md",
    "helpers/rootful.plist", "helpers/rootless.plist",
    "ContextPort-Device-MCP-Rootful.deb", "ContextPort-Device-MCP-Rootless.deb",
    "file_service.py",
    "python/lib/python3.14/encodings/__init__.py",
    "python/lib/python3.14/http/server.py",
    "python/lib/python3.14/socket.py",
    "python/lib/python3.14/threading.py",
    "python/lib/python3.14/hmac.py",
    "python/lib/python3.14/json/__init__.py",
    "python/lib/python3.14/base64.py",
    "python/lib/python3.14/traceback.py",
    "python/lib/python3.14/ast.py",
]
missing = [name for name in required if not (app / name).is_file()]
if missing:
    for name in missing:
        print("error: Missing bundled runtime dependency: " + name)
    sys.exit(1)
loader = Path(__file__).resolve().parents[1] / "ChatGPTWebView/Resources/ChatGPTModules.js"
if (app / loader.name).read_bytes() != loader.read_bytes():
    sys.exit("error: Bundled ChatGPTModules.js differs from this revision")
binary = app / plistlib.loads((app / "Info.plist").read_bytes())["CFBundleExecutable"]
dependencies = subprocess.check_output(["xcrun", "otool", "-L", str(binary)], text=True)
for name in ("WebKit", "JavaScriptCore", "SafariServices"):
    if f"/{name}.framework/{name} " not in dependencies:
        sys.exit(f"error: Missing iOS framework dependency in {binary.name}: {name}.framework")
print("Bundled runtime dependencies: all required resources present")
