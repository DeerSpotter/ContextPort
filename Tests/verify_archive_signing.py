"""Check that packaging preserves the archive's app and framework signing inputs."""
import hashlib
import pathlib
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


paths = {pathlib.Path("Info.plist")}
for bundle in (archive, package):
    for folder in ("Frameworks", "_CodeSignature"):
        paths.update(p.relative_to(bundle) for p in (bundle / folder).rglob("*"))
if mode == "unsigned":
    paths.add(pathlib.Path(plistlib.loads((archive / "Info.plist").read_bytes())["CFBundleExecutable"]))
for path in sorted(paths):
    before = fingerprint(archive / path)
    if before == ("missing",) or before != fingerprint(package / path):
        raise SystemExit(f"error: packaging changed archived signing input {path} in {mode} mode")
print(f"Verified {len(paths)} archive entries in {mode} mode")
