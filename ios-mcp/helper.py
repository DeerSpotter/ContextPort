#!/usr/bin/env python3
"""Standalone ContextPort helper. Install through the jailbreak package manager."""
import os
import secrets
import sys
from pathlib import Path

base = Path(__file__).absolute().parent
sys.path.insert(0, str(base))
from file_service import create_server

if __name__ == "__main__":
    os.umask(0o077)
    state = base / "private"
    state.mkdir(mode=0o700, exist_ok=True)
    secret = state / "pairing"
    grants = state / "grants.json"
    if sys.argv[1:] == ["pair"]:
        if not grants.exists():
            grants.write_text('{"/":"read"}')
        if not secret.exists():
            secret.write_text(secrets.token_hex(32))
        print(secret.read_text().strip())
    elif not sys.argv[1:]:
        with create_server(secret.read_text().strip(), grants, port=8092) as server:
            server.serve_forever()
    else:
        raise SystemExit("Expected pair or no arguments")
