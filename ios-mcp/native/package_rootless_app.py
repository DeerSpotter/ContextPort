#!/usr/bin/env python3
"""Wrap a finished ContextPort IPA in a normal rootless application package.

Gives the rootless app a separate bundle identity and re-signs its bundle.
Signs unsigned embedded native code and preserves existing permission policy.
"""
import argparse
import io
import hashlib
import json
import sys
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


def verify_native(path):
    # A successful shallow verification of the app alone does not establish
    # that its dynamically loaded libraries have valid code signatures.
    result = subprocess.run(
        ["codesign", "--verify", "--strict", str(path)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return result


def digest(path):
    result = hashlib.sha256()
    if path.is_symlink():
        result.update(b"L\0" + path.readlink().as_posix().encode())
        return result.hexdigest()
    if path.is_file():
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                result.update(chunk)
        return result.hexdigest()
    if not path.is_dir():
        raise ValueError(f"Cannot fingerprint native code path: {path}")
    for item in sorted(path.rglob("*"), key=lambda entry: entry.relative_to(path).as_posix()):
        relative = item.relative_to(path).as_posix().encode()
        if item.is_symlink():
            result.update(b"L\0" + relative + b"\0" + item.readlink().as_posix().encode() + b"\0")
        elif item.is_dir():
            result.update(b"D\0" + relative + b"\0")
        elif item.is_file():
            result.update(b"F\0" + relative + b"\0")
            with item.open("rb") as source:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    result.update(chunk)
    return result.hexdigest()


def ensure_signed(path, app, fish_manifest, repairs):
    result = verify_native(path)
    if result.returncode == 0:
        return
    verify_error = result.stderr.decode(errors="replace")
    display = subprocess.run(
        ["codesign", "--display", "--verbose=4", str(path)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    display_error = display.stderr.decode(errors="replace")
    # Some reviewed Fish source utilities contain a CodeDirectory but no
    # usable signature. macOS display succeeds while verify says unsigned.
    # Re-sign only the verified source file in the DEB staging tree, with
    # ordinary ad-hoc code signing, not its imported private entitlements.
    if "code object is not signed at all" not in verify_error:
        print("error: invalid embedded signature: " + str(path), file=sys.stderr, flush=True)
        for line in (verify_error + "\n" + display_error).splitlines():
            if line.strip():
                print("error: codesign diagnostic: " + line, file=sys.stderr, flush=True)
        raise RuntimeError("Embedded signature verification failed: " + str(path))
    relative = path.relative_to(app).as_posix()
    before = digest(path)
    if display.returncode == 0:
        entry = fish_manifest.get("files", {}).get(relative.removeprefix("NativeFish/"))
        if not relative.startswith("NativeFish/") or not entry or entry.get("sha256") != before:
            print("error: unexpected incomplete embedded signature: " + str(path), file=sys.stderr)
            for line in (verify_error + "\n" + display_error).splitlines():
                if line.strip():
                    print("error: codesign diagnostic: " + line, file=sys.stderr, flush=True)
            raise RuntimeError("Incomplete signature is not a verified Fish source file")
        print(f"Replacing incomplete Fish signature (rootless staging only): {relative}", flush=True)
    elif "code object is not signed at all" not in display_error:
        print("error: cannot classify unsigned code: " + str(path), file=sys.stderr)
        for line in (verify_error + "\n" + display_error).splitlines():
            if line.strip():
                print("error: codesign diagnostic: " + line, file=sys.stderr, flush=True)
        raise RuntimeError("Unknown signing state")
    else:
        print(f"Signing unsigned embedded code: {relative}", flush=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", str(path)], check=True)
    repairs[relative] = {"source_sha256": before, "signed_sha256": digest(path)}

def sign_embedded_code(app, executable, manifest_name="rootless-signing-manifest.json"):
    # Framework executables are signed as part of their framework bundle.
    # Handle other Mach-O files, including Python extension modules, first.
    # Do not sign scripts, resources, symlink aliases, or recovery archives.
    frameworks = sorted(
        (p for p in app.rglob("*.framework") if p.is_dir() and not p.is_symlink()),
        key=lambda p: len(p.parts), reverse=True,
    )
    framework_binaries = set()
    for framework in frameworks:
        info_path = framework / "Info.plist"
        if not info_path.is_file():
            raise ValueError(f"error: missing framework Info.plist: {framework}")
        metadata = plistlib.loads(info_path.read_bytes())
        binary = framework / metadata["CFBundleExecutable"]
        if not binary.is_file():
            raise ValueError(f"error: missing framework executable: {binary}")
        framework_binaries.add(binary.resolve())

    python_framework = app / "Frameworks" / "Python.framework"
    if python_framework not in frameworks:
        raise ValueError("error: missing bundled Python.framework")

    magic = {bytes.fromhex(value) for value in (
        "feedface", "cefaedfe", "feedfacf", "cffaedfe",
        "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
    )}
    native_files = []
    for path in app.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        if path.resolve() in framework_binaries or path == executable:
            continue
        with path.open("rb") as source:
            if source.read(4) not in magic:
                continue
        description = subprocess.check_output(["file", "-b", str(path)], text=True)
        if "Mach-O" in description:
            native_files.append(path)

    fish_manifest_path = app / "NativeFish" / "runtime-manifest.json"
    fish_manifest = json.loads(fish_manifest_path.read_text()) if fish_manifest_path.is_file() else {}
    repairs = {}
    for path in native_files:
        ensure_signed(path, app, fish_manifest, repairs)
    for framework in frameworks:
        ensure_signed(framework, app, fish_manifest, repairs)
    (app / manifest_name).write_text(json.dumps(
        {"re_signed_files": repairs}, indent=2, sort_keys=True) + "\n")

    # Verify the exact binary named in the device crash, as well as every
    # discovered native file. Missing/invalid code aborts the build.
    for path in sorted(framework_binaries) + native_files:
        subprocess.run(["codesign", "--verify", "--strict", str(path)], check=True)
    print(f"Verified {len(frameworks)} frameworks and {len(native_files)} other Mach-O files",
          flush=True)


def separate_identity(app, info, executable, work):
    # Use the existing signing policy, changing only app identity values.
    # Do not introduce new entitlements. Sign embedded code separately first.
    signed = subprocess.run(
        ["codesign", "--display", "--entitlements", "-", "--xml", str(executable)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
    )
    entitlements = plistlib.loads(signed.stdout) if signed.stdout.strip() else {}
    if not isinstance(entitlements, dict):
        raise ValueError("Invalid existing application entitlements")
    if entitlements.get("com.apple.private.security.no-container") is not True:
        raise ValueError("Application signature must request com.apple.private.security.no-container=true")
    if "com.apple.private.security.container-required" in entitlements:
        raise ValueError("Application signature must not require an MCM data container")
    value = entitlements.get("application-identifier")
    if isinstance(value, str) and value.endswith(ORIGINAL_ID):
        entitlements["application-identifier"] = value.removesuffix(ORIGINAL_ID) + ROOTLESS_ID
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
    verify = subprocess.run(
        ["codesign", "--display", "--entitlements", "-", "--xml", str(app / info["CFBundleExecutable"])],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
    )
    signed_entitlements = plistlib.loads(verify.stdout) if verify.stdout.strip() else {}
    if signed_entitlements.get("com.apple.private.security.no-container") is not True:
        raise ValueError("Rootless signature lost com.apple.private.security.no-container=true")
    if "com.apple.private.security.container-required" in signed_entitlements:
        raise ValueError("Rootless signature unexpectedly requires an MCM data container")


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
        sign_embedded_code(app, executable)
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
