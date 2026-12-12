#!/usr/bin/env python3
"""Verify every prepackaged runtime byte and executable mode in the final IPA."""
import hashlib
import json
import stat
import sys
import zipfile

source_sha = "f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8"
fish_sha = "654d7697aa4f3eac2ec0485bc301b7954b9973bd0349bed4221b0463a33b40ee"

def fail(message):
    raise SystemExit("error: " + message)

with zipfile.ZipFile(sys.argv[1]) as ipa:
    manifests = [n for n in ipa.namelist() if n.startswith("Payload/") and n.endswith(".app/NativeFish/runtime-manifest.json")]
    if len(manifests) != 1:
        fail("Expected one bundled Fish runtime manifest in final IPA")
    prefix = manifests[0].removesuffix("runtime-manifest.json")
    manifest = json.loads(ipa.read(manifests[0]))
    files = manifest.get("files", {})
    if manifest.get("source_sha256") != source_sha or len(files) != 1271:
        fail("Fish source or file count differs from reviewed inventory")
    if files.get("bin/fish", {}).get("sha256") != fish_sha:
        fail("Fish executable hash differs from reviewed binary")
    required = {"bin/fish", "share/fish/config.fish", "etc/fish/config.fish",
                "share/terminfo/78/xterm-256color", "share/licenses/fish-COPYING.txt",
                "THIRD_PARTY_NOTICES.md", "usr/bin/id", "bin/ls", "usr/sbin/chown"}
    if not required.issubset(files):
        fail("Fish runtime missing required components: " + str(required - files.keys()))
    actual = [n[len(prefix):] for n in ipa.namelist() if n.startswith(prefix)
              and not n.endswith("/") and n != manifests[0]]
    if len(actual) != len(set(actual)) or set(actual) != set(files):
        fail("Unexpected, duplicate or missing Fish runtime entries in final IPA")
    for name, expected in files.items():
        info = ipa.getinfo(prefix + name)
        mode = info.external_attr >> 16
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != expected["mode"]:
            fail("Fish runtime permission mismatch: " + name)
        data = ipa.read(info)
        if len(data) != expected["bytes"] or hashlib.sha256(data).hexdigest() != expected["sha256"]:
            fail("Fish runtime content mismatch: " + name)
    if files["bin/fish"]["mode"] != 0o755:
        fail("Bundled Fish is not executable")
    print(f"Verified prepackaged Fish and {len(files)-1} support/command files in {sys.argv[1]}")
