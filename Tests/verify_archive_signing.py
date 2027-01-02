"""Check app metadata and preserve the executable in unsigned troubleshooting builds."""
import hashlib
import pathlib
import json
import plistlib
import sys

archive, package = map(pathlib.Path, sys.argv[1:3])
mode = sys.argv[3]
if mode not in ("unsigned", "privileged"):
    raise SystemExit(f"error: unknown signing mode {mode}")


def fingerprint(path):
    if path.is_symlink():
        return ("link", str(path.readlink()))
    if path.is_dir():
        return ("directory",)
    if not path.is_file():
        return ("missing",)
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return (path.stat().st_mode & 0o111, digest.digest())


# The IPA packaging stage intentionally signs embedded frameworks, native
# modules and helper executables. The main executable is signed with the
# configured entitlement profile in privileged mode; unsigned mode preserves
# it verbatim for TrollStore to sign during installation.
paths = {pathlib.Path("Info.plist")}
if mode == "unsigned":
    paths.add(pathlib.Path(plistlib.loads((archive / "Info.plist").read_bytes())["CFBundleExecutable"]))
for path in sorted(paths):
    before = fingerprint(archive / path)
    if before == ("missing",) or before != fingerprint(package / path):
        raise SystemExit(f"error: packaging changed archived app metadata {path} in {mode} mode")

def fingerprint_hash(path):
    if path.is_symlink():
        return hashlib.sha256(b"L\0" + path.readlink().as_posix().encode()).hexdigest()
    if path.is_file():
        digest = hashlib.sha256()
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(chunk)
        return digest.hexdigest()
    if not path.is_dir():
        return None
    digest = hashlib.sha256()
    for item in sorted(path.rglob("*"), key=lambda entry: entry.relative_to(path).as_posix()):
        relative = item.relative_to(path).as_posix().encode()
        if item.is_symlink():
            digest.update(b"L\0" + relative + b"\0" + item.readlink().as_posix().encode() + b"\0")
        elif item.is_dir():
            digest.update(b"D\0" + relative + b"\0")
        elif item.is_file():
            digest.update(b"F\0" + relative + b"\0")
            with item.open("rb") as source:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    digest.update(chunk)
    return digest.hexdigest()


manifest = package / "ipa-signing-manifest.json"
if not manifest.is_file():
    raise SystemExit("error: missing IPA native signing manifest")
try:
    report = json.loads(manifest.read_text())
except Exception as error:
    raise SystemExit(f"error: invalid IPA native signing manifest: {error}")
repairs = report.get("re_signed_files") if isinstance(report, dict) else None
if not isinstance(repairs, dict):
    raise SystemExit("error: malformed IPA native signing manifest")
for relative, hashes in repairs.items():
    if not isinstance(hashes, dict):
        raise SystemExit(f"error: malformed signature record for {relative}")
    destination = package / relative
    if not destination.exists() or fingerprint_hash(destination) != hashes.get("signed_sha256"):
        raise SystemExit(f"error: signed native code hash mismatch for {relative}")
    source = archive / relative
    if source.exists() and fingerprint_hash(source) != hashes.get("source_sha256"):
        raise SystemExit(f"error: source native code hash mismatch for {relative}")
print(f"Verified app metadata and {len(repairs)} IPA native signing records in {mode} mode")
