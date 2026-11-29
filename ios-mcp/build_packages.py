"""Build standalone rootful and rootless Debian packages for the MCP companion."""
import io
from pathlib import Path
import sys
import tarfile


PACKAGE = "com.contextport.ios-mcp"
VERSION = "0.1.0"
SERVICE = Path(__file__).with_name("file_service.py")
README = b"""ContextPort iOS MCP
The package installs the companion script. It does not start it.
Use Python 3 from your jailbreak environment and run the script as an
account with the minimum filesystem access needed. Set a random
CONTEXTPORT_MCP_TOKEN of at least 32 characters before starting.

Rootful script: /usr/share/contextport-ios-mcp/file_service.py
Rootless script: /var/jb/usr/share/contextport-ios-mcp/file_service.py

Pass the absolute path to your grants JSON as the first argument:
    python3 /path/to/file_service.py /path/to/grants.json

Grants are canonical absolute paths mapped to "read" or "read-write".
Start with a disposable file. The service listens on 127.0.0.1:8091.
"""


def archive(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            entry = tarfile.TarInfo("./" + name)
            entry.mode = 0o644
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
    return output.getvalue()


def write_package(destination, architecture, prefix):
    control = (
        f"Package: {PACKAGE}\n"
        f"Version: {VERSION}\n"
        f"Architecture: {architecture}\n"
        "Maintainer: ContextPort\n"
        "Name: ContextPort Device MCP\n"
        "Section: Utilities\n"
        "Description: Loopback MCP file service with explicit path grants. Requires Python 3 to run.\n"
    ).encode("utf-8")
    directory = prefix + "usr/share/contextport-ios-mcp/"
    members = {
        "debian-binary": b"2.0\n",
        "control.tar.gz": archive({"control": control}),
        "data.tar.gz": archive({
            directory + "file_service.py": SERVICE.read_bytes(),
            directory + "README.txt": README,
        }),
    }
    with destination.open("wb") as output:
        output.write(b"!<arch>\n")
        for name, data in members.items():
            header = f"{name + '/':16}{0:<12}{0:<6}{0:<6}{'100644':8}{len(data):<10}\x60\n"
            output.write(header.encode("ascii"))
            output.write(data)
            if len(data) % 2:
                output.write(b"\n")


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    folder.mkdir(parents=True, exist_ok=True)
    write_package(folder / "ContextPort-Device-MCP-Rootful.deb", "iphoneos-arm", "")
    write_package(folder / "ContextPort-Device-MCP-Rootless.deb", "iphoneos-arm64", "var/jb/")
