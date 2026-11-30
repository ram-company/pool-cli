#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <version> <output file>" >&2
  exit 64
fi
version="$1"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: $version is not a version like 1.2.3." >&2; exit 1; }
installer="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install.sh"

# The copy a release uploads installs that release, not whichever is latest when someone runs it.
[ "$(grep -c '^release_version=""$' "$installer")" = 1 ] || { echo "error: $installer has no single release_version=\"\" line to stamp." >&2; exit 1; }
sed "s/^release_version=\"\"\$/release_version=\"$version\"/" "$installer" > "$2"
chmod +x "$2"
echo "path=$2"
