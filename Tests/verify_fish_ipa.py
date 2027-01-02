#!/usr/bin/env python3
"""Verify the prepackaged Fish runtime, including recorded code-signature repairs."""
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
    names = ipa.namelist()
    manifests = [n for n in names if n.startswith("Payload/")
                 and n.endswith(".app/NativeFish/runtime-manifest.json")]
    if len(manifests) != 1:
        fail("Expected one bundled Fish runtime manifest in final IPA")
    prefix = manifests[0].removesuffix("runtime-manifest.json")
    app_prefix = prefix.removesuffix("NativeFish/")
    manifest = json.loads(ipa.read(manifests[0]))
    files = manifest.get("files", {})
    if not isinstance(files, dict) or manifest.get("source_sha256") != source_sha or len(files) != 1271:
        fail("Fish source or file count differs from reviewed inventory")
    if files.get("bin/fish", {}).get("sha256") != fish_sha:
        fail("Fish executable hash differs from reviewed binary")

    signing_path = app_prefix + "ipa-signing-manifest.json"
    if names.count(signing_path) != 1:
        fail("Expected one IPA native signing manifest")
    try:
        signing_manifest = json.loads(ipa.read(signing_path))
    except (ValueError, UnicodeDecodeError) as error:
        fail(f"Invalid IPA native signing manifest: {error}")
    repairs = signing_manifest.get("re_signed_files", {})
    if not isinstance(repairs, dict):
        fail("Malformed IPA native signing manifest")

    # package.sh re-signs only embedded Mach-O files that have incomplete or
    # missing signatures. Accept those byte changes only when the packager
    # recorded both the original runtime hash and the final signed hash.
    fish_repairs = {}
    for path, record in repairs.items():
        if not isinstance(path, str) or not path.startswith("NativeFish/"):
            continue
        name = path.removeprefix("NativeFish/")
        if name not in files or not isinstance(record, dict):
            fail("Invalid Fish signature repair record: " + str(path))
        if record.get("source_sha256") != files[name].get("sha256"):
            fail("Fish signature repair source hash mismatch: " + name)
        signed_sha = record.get("signed_sha256")
        if (not isinstance(signed_sha, str) or len(signed_sha) != 64
                or any(char not in "0123456789abcdef" for char in signed_sha)):
            fail("Invalid Fish signature repair hash: " + name)
        fish_repairs[name] = record

    required = {"bin/fish", "share/fish/config.fish", "etc/fish/config.fish",
                "share/terminfo/78/xterm-256color", "share/licenses/fish-COPYING.txt",
                "THIRD_PARTY_NOTICES.md", "usr/bin/id", "bin/ls", "usr/sbin/chown"}
    if not required.issubset(files):
        fail("Fish runtime missing required components: " + str(required - files.keys()))
    actual = [n[len(prefix):] for n in names if n.startswith(prefix)
              and not n.endswith("/") and n != manifests[0]]
    if len(actual) != len(set(actual)) or set(actual) != set(files):
        fail("Unexpected, duplicate or missing Fish runtime entries in final IPA")

    matched_repairs = set()
    for name, expected in files.items():
        info = ipa.getinfo(prefix + name)
        mode = info.external_attr >> 16
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != expected["mode"]:
            fail("Fish runtime permission mismatch: " + name)
        data = ipa.read(info)
        actual_sha = hashlib.sha256(data).hexdigest()
        original_matches = (len(data) == expected["bytes"]
                            and actual_sha == expected["sha256"])
        repair = fish_repairs.get(name)
        if original_matches:
            if repair is not None:
                fail("Unexpected Fish signature repair record: " + name)
        elif repair is None or actual_sha != repair["signed_sha256"]:
            fail("Fish runtime content mismatch: " + name)
        else:
            matched_repairs.add(name)

    if matched_repairs != set(fish_repairs):
        fail("Fish signature manifest contains unmatched repair records")
    if files["bin/fish"]["mode"] != 0o755:
        fail("Bundled Fish is not executable")
    print(f"Verified prepackaged Fish and {len(files)-1} support/command files; "
          f"{len(matched_repairs)} recorded signature repair(s) in {sys.argv[1]}")
