#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <built folder> <output folder>" >&2
  exit 64
fi
built="$(cd "$1" && pwd)"
mkdir -p "$2"
output="$(cd "$2" && pwd)"
source="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

[ -x "$built/pool" ] || { echo "error: $built holds no pool binary." >&2; exit 1; }
compgen -G "$built/*.bundle" >/dev/null || { echo "error: $built holds no resource bundles beside the binary." >&2; exit 1; }

# macOS shows a name and an icon only for an app, so the tool ships as the executable of one.
app="$output/Pool CLI.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$built/pool" "$app/Contents/MacOS/pool"
# In an app the resource bundles are looked for in Resources, not beside the binary.
cp -R "$built"/*.bundle "$app/Contents/Resources/"
# The names are the ones inside Assets.car and in the plist's icon keys.
cp "$source/Release/AppIcon/Assets.car" "$source/Release/AppIcon/PoolCLI.icns" "$app/Contents/Resources/"
cp "$source/Sources/pool/Info.plist" "$app/Contents/Info.plist"

echo "$app"
