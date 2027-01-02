"""Build standalone rootful and rootless Debian packages for the MCP companion."""
import io
import plistlib
from pathlib import Path
import sys
import tarfile


PACKAGE = "com.contextport.ios-mcp"
VERSION = "0.2.0"
SERVICE = Path(__file__).with_name("file_service.py")
def archive(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            entry = tarfile.TarInfo("./" + name)
            entry.mode = 0o755 if name.endswith("ContextPortHelper") else 0o644
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
    return output.getvalue()


def launch_config(prefix):
    root = "/" + prefix
    helper = root + "usr/share/contextport-ios-mcp/ContextPortHelper"
    return plistlib.dumps(dict(Label=PACKAGE, UserName="root", RunAtLoad=True,
        KeepAlive=True, ThrottleInterval=30,
        ProgramArguments=[root + "usr/bin/python3", "-I", helper],
        StandardErrorPath="/var/log/contextport-helper.log"))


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
            directory + "ContextPortHelper": SERVICE.with_name("helper.py").read_bytes(),
            directory + PACKAGE + ".plist": launch_config(prefix),
            directory + "README.txt": SERVICE.with_name("HELPER.md").read_bytes(),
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
    helpers = folder / "helpers"
    helpers.mkdir(exist_ok=True)
    for name, source in [("ContextPortHelper", "helper.py"), ("file_service.py", "file_service.py"), ("HELPER.md", "HELPER.md")]:
        (helpers / name).write_bytes(SERVICE.with_name(source).read_bytes())
    (helpers / "ContextPortHelper").chmod(0o755)
    for kind, prefix in [("rootful", ""), ("rootless", "var/jb/")]:
        (helpers / (kind + ".plist")).write_bytes(launch_config(prefix))
    write_package(folder / "ContextPort-Device-MCP-Rootful.deb", "iphoneos-arm", "")
    write_package(folder / "ContextPort-Device-MCP-Rootless.deb", "iphoneos-arm64", "var/jb/")
