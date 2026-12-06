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
done
python3 - "$here" "$reader" "$app" <<'PY'
import pathlib, plistlib, subprocess, sys
for name, target in zip(("reader", "app"), sys.argv[2:]):
    expected = plistlib.loads((pathlib.Path(sys.argv[1]) / (name + ".plist")).read_bytes())
    result = subprocess.run(["codesign", "--display", "--entitlements", "-", "--xml", target],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.stderr:
        sys.stderr.buffer.write(result.stderr)
    if result.returncode:
        raise SystemExit(f"error: cannot extract signed entitlements from {target} (codesign exit {result.returncode})")
    try:
        actual = plistlib.loads(result.stdout)
        if not isinstance(actual, dict):
            raise ValueError("expected a plist dictionary")
    except Exception as error:
        raise SystemExit(f"error: invalid signed entitlements for {target}: {error!r}; output starts with {result.stdout[:240]!r}") from error
    for key, value in expected.items():
        if actual.get(key) != value:
            raise SystemExit(f"error: {name} signature missing or changed entitlement {key}")
PY
