#!/bin/bash
set -euo pipefail
app=$1
reader="$app/helpers/ContextPortReader"
here=$(dirname "$0")
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0 -fobjc-arc -O2 -framework Foundation "$here/DeviceReader.m" -o "$reader"
codesign --force --sign - --entitlements "$here/reader.plist" "$reader"
test -x "$reader"
codesign --verify "$reader"
launcher="$app/helpers/ContextPortTerminal"
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0 -O2 -Wall -Wextra "$here/TerminalLauncher.c" -o "$launcher"
codesign --force --sign - --entitlements "$here/terminal.plist" "$launcher"
test -x "$launcher"
codesign --verify "$launcher"
# Optional user-owned build input. CI without this input keeps local import.
if [[ -n "${CONTEXTPORT_FISH_SOURCE_IPA:-}" ]]; then
    python3 "$here/prepare_fish_runtime.py" "$CONTEXTPORT_FISH_SOURCE_IPA" "$app/NativeFish"
    test -x "$app/NativeFish/bin/fish"
else
    echo "Fish runtime not supplied at packaging; verified local import remains available."
fi
# Sign and validate every nested Mach-O before the app signature is created. This includes
# Python.framework and its extension modules, which dyld will refuse to load unsigned.
python3 - "$here" "$app" <<'PY'
import pathlib, plistlib, sys
native = pathlib.Path(sys.argv[1]).resolve()
app = pathlib.Path(sys.argv[2]).resolve()
sys.path.insert(0, str(native))
from package_rootless_app import sign_embedded_code
info = plistlib.loads((app / "Info.plist").read_bytes())
executable = (app / info["CFBundleExecutable"]).resolve()
sign_embedded_code(app, executable, "ipa-signing-manifest.json")
PY

mode=${2:-privileged}
case "$mode" in
  unsigned)
    echo "Leaving the archived app executable unsigned for installer signing."
    ;;
  privileged)
    # Apply the entitlement profile to the main app executable and seal the
    # bundle only after every nested Mach-O has a valid standalone signature.
    codesign --force --sign - --identifier "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" --entitlements "$here/app.plist" "$app"
    codesign --verify --deep --strict "$app"
    ;;
  *) echo "error: Unknown signing mode $mode" >&2; exit 1 ;;
esac
python3 - "$here" "$reader" "$app" "$launcher" "$mode" <<'PY'
import pathlib, plistlib, subprocess, sys
targets = [("reader", sys.argv[2]), ("terminal", sys.argv[4])]
if sys.argv[5] == "privileged":
    app = pathlib.Path(sys.argv[3])
    executable = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleExecutable"]
    targets.append(("app", str(app / executable)))
for name, target in targets:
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
    if name == "app":
        if actual.get("com.apple.private.security.no-container") is not True:
            raise SystemExit("error: app signature is missing com.apple.private.security.no-container=true")
        if "com.apple.private.security.container-required" in actual:
            raise SystemExit("error: app signature must not require an MCM data container")
    for key, value in expected.items():
        if actual.get(key) != value:
            raise SystemExit(f"error: {name} signature missing or changed entitlement {key}")
PY
