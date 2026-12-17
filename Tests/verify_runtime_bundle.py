#!/usr/bin/env python3
"""Fail packaging if the actual app is missing a mandatory runtime resource."""
import sys
from pathlib import Path

app = Path(sys.argv[1])
required = [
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
print("Bundled runtime dependencies: all required resources present")
