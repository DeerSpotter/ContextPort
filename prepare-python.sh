#!/bin/bash
set -euo pipefail
cache="${CONTEXTPORT_PYTHON_CACHE:-$HOME/.cache/contextport-python}"
mkdir -p "$cache"
archive="$cache/Python-3.14-iOS-support.b14.tar.gz"
digest=703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee
if [[ ! -f "$archive" ]]; then
    partial=$(mktemp "$cache/partial.XXXXXX")
    trap 'rm -f "$partial"' EXIT
    curl -fsSL --retry 3 https://github.com/beeware/Python-Apple-support/releases/download/3.14-b14/Python-3.14-iOS-support.b14.tar.gz -o "$partial"
    echo "$digest  $partial" | shasum -a 256 -c -
    mv "$partial" "$archive"
fi
# Verify cached bytes every time. A corrupted cache is reported, not used.
echo "$digest  $archive" | shasum -a 256 -c -
tar xzf "$archive"
