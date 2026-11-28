#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: $0 <output folder of package.sh, once Apple notarized it>" >&2
  exit 64
fi
output="$(cd "$1" && pwd)"
archive="pool-macos-arm64.tar.gz"
app="$output/pool/Pool CLI.app"
[ -d "$app" ] || { echo "error: $output holds no pool/Pool CLI.app; run package.sh first." >&2; exit 1; }

# The ticket inside the app lets Gatekeeper accept a quarantined copy without asking Apple online.
# Its progress goes to stderr: stdout is read as the step's outputs.
xcrun stapler staple "$app" >&2
xcrun stapler validate "$app" >&2

rm -f "$output/$archive" "$output/$archive.sha256"
# No AppleDouble files: they would land beside the binary on a volume without extended attributes.
COPYFILE_DISABLE=1 tar -czf "$output/$archive" -C "$output" pool
(cd "$output" && shasum -a 256 "$archive" > "$archive.sha256")

echo "archive=$output/$archive"
echo "checksum=$output/$archive.sha256"
echo "sha256=$(cut -d' ' -f1 "$output/$archive.sha256")"
