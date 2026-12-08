#!/usr/bin/env python3
"""Prepare the user's verified Fish runtime for their own IPA."""
import hashlib
import json
import pathlib
import stat
import sys
import zipfile

archive, destination = map(pathlib.Path, sys.argv[1:3])
expected = "f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8"
fish_digest = "654d7697aa4f3eac2ec0485bc301b7954b9973bd0349bed4221b0463a33b40ee"
prefix = "Payload/Filza.app/bins/"
allowed = set("""fish cat 7zz pwd sleep stty unzip date gzip xz kill zip dd mkdir hostname
rmdir mv ln ls cp sync chmod tar rm bzip2 tee split du renice xxd sed tset seq uname wc printf
tail script time head clear killall stat arch cut xargs what chflags id find true false which
nohup w hostinfo vm_stat lsmp sc_usage chown""".split())
if archive.stat().st_size != 20691850 or hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
    raise SystemExit("error: Fish source IPA does not match reviewed archive SHA-256")
if destination.exists():
    raise SystemExit("error: Fish destination already exists; use a fresh IPA staging directory")
destination.mkdir(parents=True)
total = 0
seen = set()
with zipfile.ZipFile(archive) as z:
    for entry in z.infolist():
        if not entry.filename.startswith(prefix):
            continue
        if entry.is_dir() or not stat.S_ISREG(entry.external_attr >> 16):
            continue
        relative = entry.filename[len(prefix):]
        parts = relative.split("/")
        if any(p in ("", ".", "..") or p.startswith(".") or chr(92) in p for p in parts):
            continue
        command = (len(parts) == 2 and parts[0] == "bin" and parts[-1] in allowed) or (
            len(parts) == 3 and parts[0] == "usr" and parts[1] in ("bin", "sbin") and parts[-1] in allowed)
        support = relative.startswith(("share/fish/", "etc/fish/", "share/licenses/", "share/terminfo/")) or relative == "README.txt"
        if not (command or support):
            continue
        total += entry.file_size
        if relative in seen or entry.file_size > 12 * 1024**2 or total > 80 * 1024**2:
            raise SystemExit("error: duplicate or oversized Fish runtime entry: " + relative)
        seen.add(relative)
        output = destination.joinpath(*parts)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_bytes(z.read(entry))
        output.chmod(0o755 if command else 0o644)
    (destination / "THIRD_PARTY_NOTICES.md").write_bytes(z.read("Payload/Filza.app/THIRD_PARTY_NOTICES.md"))
required = ["bin/fish", "share/fish/config.fish", "etc/fish/config.fish", "share/terminfo/78/xterm-256color", "share/licenses/fish-COPYING.txt"]
for item in required:
    if not (destination / item).is_file():
        raise SystemExit("error: missing Fish dependency " + item)
if hashlib.sha256((destination / "bin/fish").read_bytes()).hexdigest() != fish_digest:
    raise SystemExit("error: Fish executable SHA-256 mismatch")
if len(seen) != 1270 or total != 14600317:
    raise SystemExit(f"error: Unexpected Fish inventory: {len(seen)} files, {total} bytes")
missing_commands = allowed - {pathlib.PurePosixPath(item).name for item in seen if item.startswith(("bin/", "usr/bin/", "usr/sbin/"))}
if missing_commands:
    raise SystemExit("error: Missing expected commands: " + ", ".join(sorted(missing_commands)))
manifest = {}
for item in sorted(destination.rglob("*")):
    if item.is_file():
        manifest[item.relative_to(destination).as_posix()] = {
            "sha256": hashlib.sha256(item.read_bytes()).hexdigest(),
            "mode": stat.S_IMODE(item.stat().st_mode),
            "bytes": item.stat().st_size,
        }
(destination / "runtime-manifest.json").write_text(json.dumps(
    {"source_sha256": expected, "files": manifest}, sort_keys=True, indent=2) + "\n")
print(f"Verified Fish runtime: {len(seen)} entries, {total} bytes, original executable signatures preserved")
