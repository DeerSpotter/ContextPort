#!/bin/bash
# The vendor archive is publicly posted; pin exact bytes matching the user's
# reviewed Library copy. Never substitute an unreviewed release.
set -euo pipefail
out="${1:?Output IPA path required}"
url="https://tigisoftware.com/download/Filza_5.0.1_b6.ipa"
digest=f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8
mkdir -p "$(dirname "$out")"
tmp="$(mktemp "$(dirname "$out")/fish-source.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
if [[ -n "${CONTEXTPORT_LOCAL_FISH_IPA:-}" ]]; then
    cp "$CONTEXTPORT_LOCAL_FISH_IPA" "$tmp"
else
    curl --fail --show-error --silent --location --retry 2 --max-time 120 "$url" -o "$tmp"
fi
if [[ "$(wc -c < "$tmp" | tr -d '[:space:]')" != "20691850" ]]; then
    echo "error: Fish source archive size does not match the reviewed IPA" >&2
    exit 1
fi
echo "$digest  $tmp" | shasum -a 256 -c -
mv "$tmp" "$out"
echo "Verified Fish source: Filza beta 6, SHA-256 $digest"
