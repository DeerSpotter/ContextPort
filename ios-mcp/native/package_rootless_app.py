#!/usr/bin/env python3
"""Wrap a finished ContextPort IPA in a normal rootless application package.

Gives the rootless app a separate bundle identity and re-signs its bundle.
Preserves nested code and existing permission policy; no added privileges.
"""
import argparse
import gzip
import io
from pathlib import Path
import plistlib
import re
import subprocess
import tarfile
import tempfile


PACKAGE = "com.deerspotter.contextport"
APP_PATH = "/var/jb/Applications/ContextPortRootless.app"
ORIGINAL_ID = "com.deerspotter.ChatGPTWebView"
ROOTLESS_ID = ORIGINAL_ID + ".rootless"


def control_archive(version):
    metadata = (
        f"Package: {PACKAGE}\n"
        f"Version: {version}\n"
        "Architecture: iphoneos-arm64\n"
        "Maintainer: ContextPort\n"
        "Name: ContextPort Rootless\n"
        "Section: Applications\n"
        "Depends: firmware (>= 16.0), uikittools\n"
        "Description: ContextPort application for rootless package installation.\n"
    ).encode()
    files = {
        "control": (metadata, 0o644),
        "postinst": (b"""#!/bin/sh
set -eu
if [ "$1" = configure ]; then
    /var/jb/usr/bin/uicache -p /var/jb/Applications/ContextPortRootless.app
fi
""", 0o755),
        "prerm": (b"""#!/bin/sh
set -eu
if [ "$1" = remove ]; then
    /var/jb/usr/bin/uicache -u /var/jb/Applications/ContextPortRootless.app
fi
""", 0o755),
    }
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", format=tarfile.GNU_FORMAT) as tar:
        for name, (data, mode) in files.items():
            info = tarfile.TarInfo("./" + name)
            info.mode = mode
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def data_archive(app, output):
    def normalize(info):
        info.uid = info.gid = 0
        info.uname = info.gname = "root"
        # dpkg's unpacker rejects PAX extended headers. GNU tar preserves
        # long paths, and integer timestamps need no PAX mtime records.
        info.mtime = int(info.mtime)
        # Ordinary app package only; never create setuid/setgid files.
        info.mode &= ~0o6000
        return info

    with tarfile.open(output, mode="w:gz", format=tarfile.GNU_FORMAT, dereference=False) as tar:
        tar.add(app, arcname="." + APP_PATH, filter=normalize)
    with tarfile.open(output, mode="r:gz") as tar:
        members = tar.getmembers()
        names = {m.name.removeprefix("./") for m in members}
        assert APP_PATH.lstrip("/") + "/Info.plist" in names
        if not all(n == APP_PATH.lstrip("/") or n.startswith(APP_PATH.lstrip("/") + "/") for n in names):
            raise ValueError("Unexpected package payload path")


def write_ar(output, members):
    with output.open("wb") as archive:
        archive.write(b"!<arch>\n")
        for name, path in members:
            size = path.stat().st_size
            header = f"{name + '/':16}{0:<12}{0:<6}{0:<6}{'100644':8}{size:<10}\x60\n"
            if len(header) != 60:
                raise ValueError("Invalid DEB member header")
            archive.write(header.encode("ascii"))
            with path.open("rb") as source:
                while chunk := source.read(1024 * 1024):
                    archive.write(chunk)
            if size % 2:
                archive.write(b"\n")


def separate_identity(app, info, executable, work):
    # Use the existing signing policy, changing only app identity values.
    # Do not introduce new entitlements or alter nested executables.
    signed = subprocess.run(
        ["codesign", "--display", "--entitlements", "-", "--xml", str(executable)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
    )
    entitlements = plistlib.loads(signed.stdout) if signed.stdout.strip() else {}
    if not isinstance(entitlements, dict):
        raise ValueError("Invalid existing application entitlements")
    for key in ("application-identifier", "com.apple.private.security.container-required"):
        value = entitlements.get(key)
        if isinstance(value, str) and value.endswith(ORIGINAL_ID):
            entitlements[key] = value.removesuffix(ORIGINAL_ID) + ROOTLESS_ID
    if "keychain-access-groups" in entitlements:
        entitlements["keychain-access-groups"] = [
            value.removesuffix(ORIGINAL_ID) + ROOTLESS_ID
            if value.endswith(ORIGINAL_ID) else value
            for value in entitlements["keychain-access-groups"]
        ]
    info["CFBundleIdentifier"] = ROOTLESS_ID
    info["CFBundleDisplayName"] = "ContextPort Rootless"
    info["CFBundleName"] = "ContextPort Rootless"
    for item in info.get("CFBundleURLTypes", []):
        if item.get("CFBundleURLName") == ORIGINAL_ID + ".auth":
            item["CFBundleURLName"] = ROOTLESS_ID + ".auth"
        item["CFBundleURLSchemes"] = [
            {"chatgptwebview": "chatgptwebview-rootless",
             "com.deerspotter.contextport.oauth": "com.deerspotter.contextport.rootless.oauth"}.get(value, value)
            for value in item.get("CFBundleURLSchemes", [])
        ]
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    args = ["codesign", "--force", "--sign", "-", "--identifier", ROOTLESS_ID]
    if entitlements:
        entitlements_file = work / "rootless-entitlements.plist"
        entitlements_file.write_bytes(plistlib.dumps(entitlements))
        args += ["--entitlements", str(entitlements_file)]
    subprocess.run(args + [str(app)], check=True)
    subprocess.run(["codesign", "--verify", str(app)], check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("ipa", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="contextport-deb-") as temporary:
        work = Path(temporary)
        extracted = work / "extracted"
        subprocess.run(["ditto", "-x", "-k", str(args.ipa), str(extracted)], check=True)
        apps = list((extracted / "Payload").glob("*.app"))
        if len(apps) != 1:
            raise ValueError("IPA must contain one app bundle")
        app = apps[0]
        info = plistlib.loads((app / "Info.plist").read_bytes())
        if info.get("CFBundleIdentifier") != ORIGINAL_ID:
            raise ValueError("Unexpected ContextPort bundle identifier")
        executable = app / info["CFBundleExecutable"]
        if not executable.is_file() or not executable.stat().st_mode & 0o111:
            raise ValueError("App executable missing or not executable")
        version = f"{info['CFBundleShortVersionString']}-{info['CFBundleVersion']}"
        if not re.fullmatch(r"[0-9][A-Za-z0-9.+:~\-]*", version):
            raise ValueError("Invalid Debian version")
        separate_identity(app, info, executable, work)
        binary = work / "debian-binary"
        binary.write_bytes(b"2.0\n")
        control = work / "control.tar.gz"
        control.write_bytes(control_archive(version))
        data = work / "data.tar.gz"
        data_archive(app, data)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        write_ar(args.output, [("debian-binary", binary), ("control.tar.gz", control), ("data.tar.gz", data)])
        print(f"Packaged {args.output.name}: {APP_PATH} ({version})")


if __name__ == "__main__":
    main()
