#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <version> <sha256 of the archive>" >&2
  exit 64
fi
[[ "$1" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "error: \"$1\" is not a version such as 1.2.0" >&2; exit 64; }
[[ "$2" =~ ^[0-9a-f]{64}$ ]] || { echo "error: the checksum is not 64 lowercase hex digits" >&2; exit 64; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cask="$(sed -e "s/@VERSION@/$1/" -e "s/@SHA256@/$2/" "$here/pool.rb")"
# A placeholder left in, or a template that lost one, would publish a cask Homebrew cannot install.
if grep -q '@[A-Z0-9]*@' <<< "$cask"; then
  echo "error: Release/pool.rb has a placeholder this script does not fill" >&2
  exit 1
fi
for stanza in "version \"$1\"" "sha256 \"$2\""; do
  if [ "$(grep -cxF "  $stanza" <<< "$cask")" -ne 1 ]; then
    echo "error: the cask does not state \`$stanza\` exactly once; Release/pool.rb lost its placeholder" >&2
    exit 1
  fi
done
printf '%s\n' "$cask"
