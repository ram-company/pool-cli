#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: POOL_CODESIGN_IDENTITY=… $0 <built folder> <output folder>" >&2
  exit 64
fi
identity="${POOL_CODESIGN_IDENTITY:?Set POOL_CODESIGN_IDENTITY to the Developer ID Application identity that signs the release.}"
built="$(cd "$1" && pwd)"
mkdir -p "$2"
output="$(cd "$2" && pwd)"
source="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source/Sources/pool/Info.plist")"
identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source/Sources/pool/Info.plist")"
archive="pool-macos-arm64.tar.gz"

if [ "$(lipo -archs "$built/pool")" != "arm64" ]; then
  echo "error: $built/pool is not an arm64 binary, and the archive's name says it is." >&2
  exit 1
fi

stage="$output/pool"
rm -rf "$stage" "$output/$archive" "$output/$archive.sha256" "$output/pool-notarize.zip"
mkdir -p "$stage"
app="$("$source/Release/app.sh" "$built" "$stage")"
cp "$source/LICENSE" "$source/NOTICE" "$source/POOLKIT-TERMS.md" "$source/THIRD_PARTY_NOTICES.md" "$stage/"

# Apple notarizes only a hardened runtime with a secure timestamp; under it Photos needs its entitlement.
codesign --force --options runtime --timestamp \
  --identifier "$identifier" \
  --entitlements "$source/Release/pool.entitlements" \
  ${POOL_CODESIGN_KEYCHAIN:+--keychain "$POOL_CODESIGN_KEYCHAIN"} \
  --sign "$identity" "$app"
codesign --verify --strict --verbose=2 "$app"

# What the notary service takes; once Apple accepts it, archive.sh staples the same signed app and archives it.
ditto -c -k --keepParent "$stage" "$output/pool-notarize.zip"

echo "version=$version"
echo "notarize=$output/pool-notarize.zip"
