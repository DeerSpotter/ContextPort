#!/bin/bash
set -eo pipefail
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl -fsSL --retry 3 https://github.com/beeware/Python-Apple-support/releases/download/3.14-b14/Python-3.14-iOS-support.b14.tar.gz -o "$archive"
echo "703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee  $archive" | shasum -a 256 -c -
tar xzf "$archive"
