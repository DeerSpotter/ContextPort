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
import time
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
    # The sandbox can open its own container without enumerating /private/var.
    home = os.path.realpath(os.path.expanduser("~"))
    prefix = tuple(home.strip("/").split("/"))
    if home.startswith("/private/var/mobile/Containers/Data/Application/") and parts[:len(prefix)] == prefix and len(parts) > len(prefix):
        directory = os.open(home, directory_flags)
        parts = parts[len(prefix):]
    else:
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


def relative_open(root, parts):
    fd = os.open(".", os.O_RDONLY | os.O_DIRECTORY, dir_fd=root)
    try:
        for index, part in enumerate(parts):
            if part in ("", ".", "..") or "/" in part or "\0" in part:
                raise ValueError("Invalid shared path")
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            if index + 1 < len(parts):
                flags |= os.O_DIRECTORY
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        return os.dup(fd)
    finally:
        os.close(fd)


class DeviceServer(HTTPServer):
    def __init__(self, *args):
        import threading
        self.lock = threading.Lock()
        self.reader = None
        self.pending = None
        self.shared = None
        self.scope = ""
        super().__init__(*args)

    def mount(self, fd, scope, reader=None):
        with self.lock:
            if scope != self.scope or fd < 0 or (self.shared is not None and not os.path.samestat(os.fstat(fd), os.fstat(self.shared))):
                self.pending = None
            previous = self.shared
            self.shared = os.dup(fd) if fd >= 0 else None
            self.reader = reader
            self.scope = scope
            if previous is not None:
                os.close(previous)

    def propose(self, path, text, scope=None, *, deleting=False):
        import secrets
        if not isinstance(path, str) or not isinstance(text, str) or len(text.encode()) > 65536 or "\0" in text:
            raise ValueError("Expected a relative path and up to 64 KiB of UTF-8 text")
        parts = path.split("/")
        if any(p in ("", ".", "..") or not p.isprintable() for p in parts):
            raise ValueError("Invalid relative destination")
        with self.lock:
            if self.shared is None or (scope is not None and scope != self.scope):
                raise PermissionError("Shared folder changed")
            if self.pending:
                raise ValueError("Review the pending file change in Device Permissions first")
            if self.reader is not None:
                try:
                    fd = self.reader(self.shared, "/" + path)
                except FileNotFoundError:
                    original = None
                else:
                    try:
                        info = os.fstat(fd)
                        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                            raise PermissionError("Expected a regular single-link file")
                        original = (info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_mode)
                    finally:
                        os.close(fd)
            else:
                parent = relative_open(self.shared, parts[:-1])
                try:
                    original = self.identity(parent, parts[-1])
                finally:
                    os.close(parent)
            if deleting and original is None:
                raise FileNotFoundError("No file to delete")
            ticket = secrets.token_hex(16)
            self.pending = dict(id=ticket, path=path, text=text, deleting=deleting, replacing=original is not None,
                                original=original, scope=self.scope)
            return dict(status="pending_device_approval", id=ticket, path=path)

    @staticmethod
    def identity(parent, name):
        try:
            info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            return None
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise PermissionError("Only regular single-link files may be replaced")
        return (info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_mode)

    def review(self, action, ticket, scope, backup_folder=None):
        import secrets
        with self.lock:
            item = self.pending
            if not item:
                return "{}"
            if scope != self.scope or item["scope"] != scope:
                raise PermissionError("The active share changed")
            if action in ("preview", "claim_device"):
                result = {k: item[k] for k in ("id", "path", "text", "replacing", "deleting")}
                original = item["original"]
                result["identity"] = "new" if original is None else ":".join(
                    str(n) for n in (original[0] & 0xffffffff, *original[1:]))
                if action == "claim_device":
                    if self.reader is None or ticket != item["id"]:
                        raise PermissionError("Review the current device request again")
                    self.pending = None
                return json.dumps(result)
            if ticket != item["id"] or action not in ("approve", "reject"):
                raise PermissionError("Review the current request again")
            if action == "reject":
                self.pending = None
                return "Rejected"
            parts = item["path"].split("/")
            parent = relative_open(self.shared, parts[:-1])
            name = parts[-1]
            temp = ".contextport-" + secrets.token_hex(16)
            created = False
            try:
                if item["deleting"]:
                    if not backup_folder:
                        raise PermissionError("Local backup destination required")
                    if self.identity(parent, name) != item["original"]:
                        raise PermissionError("File changed since review")
                    import shutil
                    backup = os.path.join(backup_folder, secrets.token_hex(16) + "-" + name)
                    source = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
                    with os.fdopen(source, "rb") as original:
                        info = os.fstat(source)
                        if (info.st_dev, info.st_ino) != item["original"][:2]:
                            raise PermissionError("File changed before backup")
                        out = os.open(backup, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                        with os.fdopen(out, "wb") as saved:
                            shutil.copyfileobj(original, saved)
                            saved.flush()
                            os.fsync(saved.fileno())
                    if self.identity(parent, name) != item["original"]:
                        raise PermissionError("File changed during backup")
                    os.unlink(name, dir_fd=parent)
                    self.pending = None
                    return "Deleted " + item["path"] + ". Backup saved as " + os.path.basename(backup)
                fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=parent)
                created = True
                with os.fdopen(fd, "wb") as out:
                    out.write(item["text"].encode())
                    if item["original"]:
                        os.fchmod(fd, item["original"][-1] & 0o777)
                    out.flush()
                    os.fsync(fd)
                if self.identity(parent, name) != item["original"]:
                    raise PermissionError("Destination changed since review. Reject and request again.")
                if item["replacing"]:
                    os.replace(temp, name, src_dir_fd=parent, dst_dir_fd=parent)
                    created = False
                else:
                    os.link(temp, name, src_dir_fd=parent, dst_dir_fd=parent, follow_symlinks=False)
                self.pending = None
                return "Saved " + item["path"]
            finally:
                try:
                    if created:
                        os.unlink(temp, dir_fd=parent)
                finally:
                    os.close(parent)

    def server_close(self):
        self.mount(-1, "")
        super().server_close()

    def open_shared(self, parts, scope=None):
        with self.lock:
            if self.shared is None or (scope is not None and scope != self.scope):
                raise PermissionError("Shared folder changed or unavailable")
            if self.reader is not None:
                if any(p in ("", ".", "..") or "/" in p or "\0" in p for p in parts):
                    raise ValueError("Invalid shared path")
                return self.reader(self.shared, "/" + "/".join(parts))
            return relative_open(self.shared, parts)


def shared_tool(params, server):
    args = params["arguments"]
    listing = params["name"] == "list_files"
    path = args.get("path", ".")
    if not isinstance(path, str) or len(path) > 4096:
        raise ValueError("Invalid path")
    parts = [] if path in ("", ".") else path.split("/")
    offset = args.get("offset", 0)
    limit = args.get("limit", 100 if listing else 8192)
    if type(offset) != int or type(limit) != int or offset < 0 or not 1 <= limit <= (100 if listing else 16384):
        raise ValueError("Invalid offset or limit")
    fd = server.open_shared(parts, args.get("scope"))
    try:
        info = os.fstat(fd)
        result = dict(path=path)
        if listing:
            names = []
            with os.scandir(fd) as entries:
                for entry in entries:
                    if entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        names.append(entry.name + "/")
                    elif entry.is_file(follow_symlinks=False) and entry.stat(follow_symlinks=False).st_nlink == 1:
                        names.append(entry.name)
                    if len(names) > 10000:
                        raise ValueError("Select a smaller folder")
            names.sort()
            start = min(offset, len(names))
            end = min(start + limit, len(names))
            result.update(entries=names[start:end], next_offset=end, eof=end == len(names))
        else:
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or offset > info.st_size:
                raise ValueError("Expected a regular single-link file and valid offset")
            os.lseek(fd, offset, os.SEEK_SET)
            data = os.read(fd, limit)
            end = offset + len(data)
            result.update(size=info.st_size, next_offset=end, eof=end >= info.st_size or not data)
            try:
                if b"\0" in data:
                    raise ValueError()
                result["text"] = data.decode()
            except ValueError:
                result["base64"] = base64.b64encode(data).decode()
        return json.dumps(result)
    finally:
        os.close(fd)


SHARED_TOOLS = [
    dict(name=name, description=description, inputSchema=dict(type="object",
         properties=dict(path=dict(type="string"), offset=dict(type="integer", minimum=0),
                         limit=dict(type="integer", minimum=1, maximum=maximum),
                         scope=dict(type="string")), additionalProperties=False))
    for name, description, maximum in (
        ("list_files", "List a page under WebDAV /shared/. Use relative paths and entry offsets.", 100),
        ("read_chunk", "Read a page under WebDAV /shared/. Use relative paths and byte offsets.", 16384))
]


SHARED_TOOLS.append(dict(name="request_write", description="Queue a UTF-8 file for local review. Pending is not saved.",
    inputSchema=dict(type="object", required=["path", "text"], additionalProperties=False,
                     properties={key: dict(type="string") for key in ("path", "text", "scope")})))


SHARED_TOOLS.append(dict(name="request_delete", description="Propose deletion of one regular file for local approval.",
    inputSchema=dict(type="object", required=["path"], additionalProperties=False,
                     properties={key: dict(type="string") for key in ("path", "scope")})))


class Handler(BaseHTTPRequestHandler):
    def do_PUT(self):
        from urllib.parse import unquote
        if self.headers.get("Origin") or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
            return self.send_json(403)
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), self.server.authorization):
            return self.send_json(401)
        if not self.path.startswith("/shared/"):
            return self.send_json(403)
        try:
            length = int(self.headers.get("Content-Length", "-1"))
            if not 0 <= length <= 65536:
                return self.send_json(413)
            data = self.rfile.read(length)
            if len(data) != length:
                return self.send_json(400)
            path = unquote(self.path[8:].split("?", 1)[0], errors="strict")
            result = self.server.propose(path, data.decode())
        except (ValueError, OSError) as error:
            return self.send_json(409, str(error))
        self.send_json(202, result)

    def authorized_read(self):
        supplied = self.headers.get("Authorization", "")
        if hmac.compare_digest(supplied.encode(), self.server.authorization):
            return True
        if not supplied.startswith("ContextPort "):
            return False
        try:
            stamp, nonce, signature = supplied[12:].split(".")
            now = int(time.time())
            if abs(now - int(stamp)) > 30 or len(nonce) != 36:
                return False
            message = "\n".join((self.command, self.path, stamp, nonce))
            expected = hmac.digest(self.server.authorization[7:], message.encode(), "sha256").hex()
            if not hmac.compare_digest(signature, expected):
                return False
            used = getattr(self.server, "used", {})
            self.server.used = {k: v for k, v in used.items() if v >= now - 30}
            if nonce in self.server.used:
                return False
            self.server.used[nonce] = int(stamp)
            return True
        except (ValueError, TypeError):
            return False

    def dav(self):
        from urllib.parse import quote, unquote
        from xml.etree import ElementTree as xml
        if self.headers.get("Origin") or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
            return self.send_json(403)
        if not self.authorized_read():
            return self.send_json(401)
        if self.command == "OPTIONS":
            self.send_response(200)
            self.send_header("Allow", "OPTIONS, PROPFIND, GET, HEAD" + (", PUT" if self.server.shared is not None and self.path.startswith("/shared/") else ""))
            self.send_header("DAV", "1")
            self.end_headers()
            return
        try:
            raw = unquote(self.path.split("?", 1)[0], errors="strict").rstrip("/")
            parts = components(raw) if raw else ()
            grants = dict(self.server.grants)
            mounted = self.server.shared is not None
            if mounted:
                grants[("shared",)] = "read"

            def open_path(path):
                if mounted and path[:1] == ("shared",):
                    return self.server.open_shared(path[1:])
                return open_file(path, False)
            permitted = any(parts[:len(g)] == g for g in grants)
            children = {g[len(parts)] for g in grants if len(g) > len(parts) and g[:len(parts)] == parts}
            if not permitted and not children:
                return self.send_json(403)
            if self.command != "PROPFIND":
                if not permitted or not parts:
                    return self.send_json(403)
                with os.fdopen(open_path(parts), "rb") as stream:
                    info = os.fstat(stream.fileno())
                    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                        return self.send_json(403)
                    self.send_response(200)
                    self.send_header("Content-Length", str(info.st_size))
                    self.end_headers()
                    if self.command == "GET":
                        remaining = info.st_size
                        while remaining:
                            chunk = stream.read(min(65536, remaining))
                            if not chunk:
                                break
                            self.wfile.write(chunk)
                            remaining -= len(chunk)
                    return
            depth = self.headers.get("Depth", "1")
            if depth not in ("0", "1"):
                return self.send_json(403)
            tree = xml.Element("{DAV:}multistatus")
            listing = []
            def add(parent, tag, value=None):
                node = xml.SubElement(parent, "{DAV:}" + tag)
                node.text = value
                return node
            def entry(path, info=None):
                folder = info is None or stat.S_ISDIR(info.st_mode)
                if not folder and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
                    return
                if path != parts:
                    listing.append(dict(name=path[-1], directory=folder))
                row = add(tree, "response")
                add(row, "href", quote("/" + "/".join(path)) + ("/" if folder and path else ""))
                group = add(row, "propstat")
                prop = add(group, "prop")
                kind = add(prop, "resourcetype")
                if folder:
                    add(kind, "collection")
                else:
                    add(prop, "getcontentlength", str(info.st_size))
                add(group, "status", "HTTP/1.1 200 OK")
            if permitted:
                fd = open_path(parts) if parts else os.open("/", os.O_RDONLY | os.O_DIRECTORY)
                try:
                    info = os.fstat(fd)
                    entry(parts, info)
                    if depth == "1" and stat.S_ISDIR(info.st_mode):
                        for name in sorted(os.listdir(fd)):
                            entry(parts + (name,), os.stat(name, dir_fd=fd, follow_symlinks=False))
                finally:
                    os.close(fd)
            else:
                entry(parts)
                if depth == "1":
                    for name in sorted(children):
                        child = parts + (name,)
                        if child in grants:
                            fd = open_path(child)
                            try:
                                entry(child, os.fstat(fd))
                            finally:
                                os.close(fd)
                        else:
                            entry(child)
            if self.headers.get("Accept") == "application/json":
                return self.send_json(200, dict(uid=os.geteuid(), items=listing))
            data = xml.tostring(tree, encoding="utf-8", xml_declaration=True)
        except FileNotFoundError as error:
            return self.send_json(404, str(error))
        except (ValueError, OSError) as error:
            return self.send_json(403, str(error))
        self.send_response(207)
        self.send_header("Content-Type", "application/xml; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_OPTIONS = do_PROPFIND = do_GET = do_HEAD = dav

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
        if self.headers.get("Origin") or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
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
            result = {"tools": [tool for tool in TOOLS if tool["name"] != "write_file" or "read-write" in self.server.grants.values()] + (SHARED_TOOLS if self.server.shared is not None else [])}
        elif method == "tools/call":
            try:
                params = request["params"]
                if params["name"] == "request_delete":
                    args = params["arguments"]
                    answer = json.dumps(self.server.propose(args["path"], "", args.get("scope"), deleting=True))
                elif params["name"] == "request_write":
                    args = params["arguments"]
                    answer = json.dumps(self.server.propose(args["path"], args["text"], args.get("scope")))
                elif params["name"] in ("list_files", "read_chunk"):
                    answer = shared_tool(params, self.server)
                else:
                    answer = run_tool(params, self.server.grants)
                result = {"content": [{"type": "text", "text": answer}]}
            except (OSError, ValueError, KeyError, TypeError) as error:
                result = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
        else:
            return self.send_json(200, {**envelope, "error": {
                "code": -32601, "message": "Method not found",
            }})
        self.send_json(200, {**envelope, "result": result})


def create_server(token, path, port=8091):
    if len(token) < 32:
        raise ValueError("Use a random token of at least 32 characters")
    with open(path, encoding="utf-8") as config:
        grants = {}
        for name, access in json.load(config).items():
            scope = () if name == "/" and access == "read" else components(name)
            if scope in grants and grants[scope] != access:
                raise ValueError("Conflicting permissions for the same file or directory")
            grants[scope] = access
    if any(access not in ("read", "read-write") for access in grants.values()):
        raise ValueError("Unknown grant mode")
    server = DeviceServer(("127.0.0.1", port), Handler)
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
