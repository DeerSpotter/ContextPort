#!/bin/bash
set -euo pipefail
app=$1
reader="$app/helpers/ContextPortReader"
here=$(dirname "$0")
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0 -fobjc-arc -O2 -framework Foundation "$here/DeviceReader.m" -o "$reader"
codesign --force --sign - --entitlements "$here/reader.plist" "$reader"
while IFS= read -r -d "" framework; do
  codesign --force --sign - "$framework"
done < <(find "$app/Frameworks" -depth -type d -name "*.framework" -print0)
codesign --force --sign - --entitlements "$here/app.plist" "$app"
test -x "$reader"
for target in "$reader" "$app"; do
  codesign --verify "$target"
  codesign -d --entitlements - "$target" | plutil -lint -
done
python3 - "$here" "$reader" "$app" <<'PY'
import pathlib, plistlib, subprocess, sys
for name, target in zip(("reader", "app"), sys.argv[2:]):
    expected = plistlib.loads((pathlib.Path(sys.argv[1]) / (name + ".plist")).read_bytes())
    actual = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", "-", target]))
    for key, value in expected.items():
        if actual.get(key) != value:
            raise SystemExit(f"error: {name} signature missing or changed entitlement {key}")
PY
