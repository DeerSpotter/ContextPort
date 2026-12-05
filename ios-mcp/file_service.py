"""Loopback MCP file service for an iOS device with Python 3.

Start with CONTEXTPORT_MCP_TOKEN set to a random secret:
    python3 file_service.py /private/path/to/grants.json

Example grants.json (use real, canonical iOS paths):
    {"/private/var/mobile/Documents": "read",
     "/private/var/mobile/ContextPortScratch": "read-write"}

This standalone companion uses the permissions of its OS account.
Restart after editing grants. Test with a disposable directory first.
"""
import base64
import hmac
import json
import os
import stat
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


LIMIT = 256 * 1024
VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26")
TOOLS = [
    {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "properties": properties,
            "required": list(properties),
            "additionalProperties": False,
        },
    }
    for name, description, properties in (
        ("read_file", "Read an approved regular file as base64.",
         {"path": {"type": "string"}}),
        ("write_file", "Replace the contents of an existing approved file.",
         {"path": {"type": "string"}, "base64": {"type": "string"}}),
    )
]


def components(path, *, platform=sys.platform):
    if not isinstance(path, str) or not path.startswith("/"):
        raise ValueError("Expected an absolute path")
    parts = path[1:].split("/")
    if any(part in ("", ".", "..") or "\0" in part for part in parts):
        raise ValueError("Expected a canonical path below the filesystem root")
    # iOS exposes /var through a system alias. Normalize both grants and
    # requests before matching, without following any user-controlled links.
    if parts[0] == "var" and platform in ("ios", "darwin"):
        parts.insert(0, "private")
    return tuple(parts)


def open_file(parts, writing):
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    directory = os.open("/", directory_flags)
    try:
        for part in parts[:-1]:
            child = os.open(part, directory_flags, dir_fd=directory)
            os.close(directory)
            directory = child
        access = os.O_WRONLY if writing else os.O_RDONLY
        return os.open(parts[-1], access | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)


def run_tool(params, grants):
    name = params["name"]
    if name not in ("read_file", "write_file"):
        raise ValueError("Unknown tool")
    args = params["arguments"]
    writing = name == "write_file"
    parts = components(args["path"])
    matches = [(len(scope), access) for scope, access in grants.items()
               if parts[:len(scope)] == scope]
    access = max(matches, default=(0, None))[1]
    if access is None or (writing and access != "read-write"):
        raise ValueError("Path permission denied")

    if writing:
        data = base64.b64decode(args["base64"], validate=True)
        if len(data) > LIMIT:
            raise ValueError("File exceeds the transfer limit")

    descriptor = open_file(parts, writing)
    with os.fdopen(descriptor, "wb" if writing else "rb") as handle:
        metadata = os.fstat(handle.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
            raise ValueError("Expected a regular file with one link")
        if writing:
            handle.write(data)
            handle.flush()
            os.ftruncate(handle.fileno(), len(data))
            return "File updated."
        data = handle.read(LIMIT + 1)
        if len(data) > LIMIT:
            raise ValueError("File exceeds the transfer limit")
        return base64.b64encode(data).decode("ascii")


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(5)
        super().setup()

    def send_json(self, status, payload=None):
        data = json.dumps(payload).encode("utf-8") if payload is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if self.path != "/mcp":
            return self.send_json(404)
        if self.headers.get("Origin") or self.headers.get("Host") != "127.0.0.1:8091":
            return self.send_json(403)
        supplied = self.headers.get("Authorization", "").encode("utf-8")
        if not hmac.compare_digest(supplied, self.server.authorization):
            return self.send_json(401)
        try:
            length = int(self.headers["Content-Length"])
            if not 0 < length <= LIMIT * 2:
                return self.send_json(413)
            request = json.loads(self.rfile.read(length))
            if request["jsonrpc"] != "2.0":
                raise ValueError("Invalid JSON-RPC version")
            method = request["method"]
        except (ValueError, KeyError, TypeError):
            return self.send_json(400)

        if "id" not in request:
            return self.send_json(202)
        envelope = {"jsonrpc": "2.0", "id": request["id"]}
        if method == "initialize":
            requested = request.get("params", {}).get("protocolVersion")
            result = {
                "protocolVersion": requested if requested in VERSIONS else VERSIONS[0],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "contextport-ios-files", "version": "0.1.0"},
            }
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            try:
                answer = run_tool(request["params"], self.server.grants)
                result = {"content": [{"type": "text", "text": answer}]}
            except (OSError, ValueError, KeyError, TypeError) as error:
                result = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
        else:
            return self.send_json(200, {**envelope, "error": {
                "code": -32601, "message": "Method not found",
            }})
        self.send_json(200, {**envelope, "result": result})


def create_server(token, path):
    if len(token) < 32:
        raise ValueError("Use a random token of at least 32 characters")
    with open(path, encoding="utf-8") as config:
        grants = {}
        for name, access in json.load(config).items():
            scope = components(name)
            if scope in grants and grants[scope] != access:
                raise ValueError("Conflicting permissions for the same file or directory")
            grants[scope] = access
    if any(access not in ("read", "read-write") for access in grants.values()):
        raise ValueError("Unknown grant mode")
    server = HTTPServer(("127.0.0.1", 8091), Handler)
    server.grants = grants
    server.authorization = ("Bearer " + token).encode("utf-8")
    return server


def start_embedded(token, path):
    from threading import Thread
    server = create_server(token, path)
    try:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        return server, thread
    except Exception:
        server.server_close()
        raise


def main():
    with create_server(os.environ["CONTEXTPORT_MCP_TOKEN"], sys.argv[1]) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
