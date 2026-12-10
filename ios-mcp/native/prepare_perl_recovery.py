#!/usr/bin/env python3
"""Bundle an unchanged upstream Perl DEB as data; never install or execute it."""
import hashlib
import json
import lzma
from pathlib import Path
import re
import sys
import subprocess
import tempfile
import zipfile

BASE = "https://apt.procurs.us/"
INDEX = BASE + "dists/1900/main/binary-iphoneos-arm64/Packages.xz"
RELATIVE = "pool/main/iphoneos-arm64-rootless/1900/perl/perl_5.32.1_iphoneos-arm64.deb"
NAME = "perl_5.32.1_iphoneos-arm64.deb"
SIZE = 8340854
SHA256 = "0bbbdf573dc818baa3ce21bb34a3544e319f073df070f90b76183afe4928418a"

def fail(message):
    raise SystemExit("error: Perl recovery: " + message)

def get(url, limit):
    # Procursus rejects the default urllib client with HTTP 403.
    # Do not follow redirects outside the pinned repository.
    with tempfile.TemporaryDirectory() as folder:
        target = Path(folder) / "download"
        result = subprocess.run([
            "curl", "--disable", "--fail", "--silent", "--show-error",
            "--proto", "=https", "--connect-timeout", "15", "--max-time", "120",
            "--retry", "2", "--max-filesize", str(limit), "--output", str(target),
            "--write-out", "%{http_code}", url
        ], capture_output=True, text=True)
        if result.returncode or result.stdout != "200":
            fail(f"GET {url} HTTP {result.stdout} (curl {result.returncode}) {result.stderr.strip()}")
        if target.stat().st_size > limit:
            fail("repository response exceeds size limit: " + url)
        return target.read_bytes()

def verify(data, manifest):
    if (manifest.get("package"), manifest.get("version"), manifest.get("architecture")) != ("perl", "5.32.1", "iphoneos-arm64"):
        fail("wrong package identity")
    if manifest.get("source") != BASE + RELATIVE or manifest.get("index") != INDEX:
        fail("unexpected package provenance")
    if len(data) != SIZE or manifest.get("size") != SIZE:
        fail("incorrect DEB size")
    if not data.startswith(b"!<arch>\n"):
        fail("invalid DEB archive")
    if manifest.get("sha256") != SHA256 or hashlib.sha256(data).hexdigest() != SHA256:
        fail("DEB SHA-256 mismatch")

def build(destination):
    index = lzma.decompress(get(INDEX, 4_000_000)).decode("utf-8")
    matches = []
    for paragraph in index.split("\n\n"):
        fields = {}
        for line in paragraph.splitlines():
            if line and not line[0].isspace() and ": " in line:
                key, value = line.split(": ", 1)
                fields[key] = value
        if (fields.get("Package"), fields.get("Version"), fields.get("Architecture")) == ("perl", "5.32.1", "iphoneos-arm64"):
            matches.append(fields)
    if len(matches) != 1:
        fail("expected exactly one matching Perl package in upstream index")
    entry = matches[0]
    filename = entry.get("Filename", "").removeprefix("./")
    if filename != RELATIVE or entry.get("Size") != str(SIZE):
        fail("upstream package filename or size changed")
    digest = entry.get("SHA256", "").lower()
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        fail("upstream index has no valid SHA-256")
    if digest != SHA256:
        fail("upstream digest differs from the pinned Perl package")
    manifest = {"package": "perl", "version": "5.32.1", "architecture": "iphoneos-arm64",
                "size": SIZE, "sha256": digest, "source": BASE + RELATIVE, "index": INDEX,
                "depends": entry.get("Depends", ""), "source_project": "https://github.com/ProcursusTeam/Procursus",
                "perl_source": "https://www.cpan.org/src/5.0/perl-5.32.1.tar.gz",
                "verification": "HTTPS upstream package index SHA-256; no independent APT signature verification"}
    data = get(BASE + RELATIVE, SIZE)
    verify(data, manifest)
    destination.mkdir(parents=True, exist_ok=True)
    (destination / NAME).write_bytes(data)
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print("Verified Perl recovery archive:", digest, "dependencies:", manifest["depends"])

def verify_ipa(path):
    with zipfile.ZipFile(path) as ipa:
        matches = [name for name in ipa.namelist() if re.fullmatch(r"Payload/[^/]+\.app/PerlRecovery/manifest\.json", name)]
        if len(matches) != 1:
            fail("final IPA does not contain exactly one recovery manifest")
        manifest = json.loads(ipa.read(matches[0]))
        package = matches[0].rsplit("/", 1)[0] + "/" + NAME
        if ipa.namelist().count(package) != 1:
            fail("final IPA does not contain exactly one Perl DEB")
        verify(ipa.read(package), manifest)
        print("Final IPA contains verified unchanged Perl DEB:", manifest["sha256"])

if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--verify-ipa":
        verify_ipa(Path(sys.argv[2]))
    elif len(sys.argv) == 2:
        build(Path(sys.argv[1]))
    else:
        fail("usage: prepare_perl_recovery.py DESTINATION or --verify-ipa IPA")
