#!/usr/bin/env bash
set -euo pipefail

installer="$(cd "$(dirname "$0")/.." && pwd)/install.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
app="Pool CLI.app"
failures=0

check() {
  if eval "$2"; then echo "ok: $1"; else echo "FAILED: $1" >&2; failures=$((failures + 1)); fi
}

# A source folder with an app whose executable prints its build, plus the named licence files.
source_folder() {
  local folder="$root/$1" build="$2"
  shift 2
  mkdir -p "$folder/$app/Contents/MacOS"
  printf '#!/bin/sh\necho %s\n' "$build" > "$folder/$app/Contents/MacOS/pool"
  chmod +x "$folder/$app/Contents/MacOS/pool"
  plutil -create xml1 "$folder/$app/Contents/Info.plist"
  plutil -insert CFBundleExecutable -string pool "$folder/$app/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string day.pool.cli "$folder/$app/Contents/Info.plist"
  # The installer reads who signed the app it places.
  codesign --force --sign - "$folder/$app" 2> /dev/null
  local file
  for file in "$@"; do echo "$build $file" > "$folder/$file"; done
  echo "$folder"
}

install_from() {
  POOL_INSTALL_PREFIX="$1" POOL_INSTALL_FROM="$2" bash "$installer" > "$root/out.txt" 2>&1
}

# An earlier release's layout: PolyForm texts in LICENSES, LICENSE.md and the notices.
old_release() {
  local prefix="$root/$1"
  install_from "$prefix" "$(source_folder "$1-source" old THIRD_PARTY_NOTICES.md)"
  local share="$prefix/share/pool"
  echo old > "$share/LICENSE.md"
  mkdir -p "$share/LICENSES"
  echo old > "$share/LICENSES/PolyForm-Noncommercial-1.0.0.md"
  echo old > "$share/LICENSES/PolyForm-Small-Business-1.0.0.md"
  echo "$prefix"
}

prefix="$(old_release upgrade)"
share="$prefix/share/pool"
install_from "$prefix" "$(source_folder upgrade-new new LICENSE NOTICE POOLKIT-TERMS.md THIRD_PARTY_NOTICES.md)"
check "a release replaces the old licence files" \
  '[ "$(cat "$share/LICENSE")" = "new LICENSE" ] && [ -f "$share/NOTICE" ] && [ "$(cat "$share/POOLKIT-TERMS.md")" = "new POOLKIT-TERMS.md" ] && [ "$(cat "$share/THIRD_PARTY_NOTICES.md")" = "new THIRD_PARTY_NOTICES.md" ]'
check "the old names go with a new LICENSE" '[ ! -e "$share/LICENSE.md" ] && [ ! -e "$share/LICENSES" ]'

install_from "$prefix" "$(source_folder local local)"
check "a build without licence files leaves the placed ones" \
  '[ "$(cat "$share/LICENSE")" = "new LICENSE" ] && [ "$(cat "$share/THIRD_PARTY_NOTICES.md")" = "new THIRD_PARTY_NOTICES.md" ]'
check "and still places its app" '[ "$("$prefix/bin/pool")" = local ]'

prefix="$(old_release local-over-old)"
share="$prefix/share/pool"
install_from "$prefix" "$(source_folder local-over-old-new local)"
check "the old names stay while no new LICENSE replaces them" \
  '[ -f "$share/LICENSE.md" ] && [ -f "$share/LICENSES/PolyForm-Small-Business-1.0.0.md" ] && [ -f "$share/THIRD_PARTY_NOTICES.md" ]'

prefix="$(old_release folder)"
share="$prefix/share/pool"
mkdir "$share/NOTICE"
echo mine > "$share/NOTICE/notes.txt"
check "a folder named NOTICE stops the install" \
  '! install_from "$prefix" "$(source_folder folder-new new LICENSE NOTICE)"'
check "with the folder, the old app and the old licence files untouched" \
  '[ "$(cat "$share/NOTICE/notes.txt")" = mine ] && [ "$("$prefix/bin/pool")" = old ] && [ -f "$share/LICENSE.md" ] && [ ! -e "$share/LICENSE" ]'

prefix="$(old_release extra)"
share="$prefix/share/pool"
echo mine > "$share/LICENSES/notes.txt"
install_from "$prefix" "$(source_folder extra-new new LICENSE NOTICE)"
check "a LICENSES folder holding more than the old texts stays" '[ "$(cat "$share/LICENSES/notes.txt")" = mine ]'

prefix="$root/downgrade"
share="$prefix/share/pool"
install_from "$prefix" "$(source_folder downgrade-new new LICENSE NOTICE THIRD_PARTY_NOTICES.md)"
echo mine > "$share/POOLKIT-TERMS.md"
older="$(source_folder downgrade-old old LICENSE.md THIRD_PARTY_NOTICES.md)"
mkdir "$older/LICENSES"
echo old > "$older/LICENSES/PolyForm-Noncommercial-1.0.0.md"
echo old > "$older/LICENSES/PolyForm-Small-Business-1.0.0.md"
install_from "$prefix" "$older"
check "an earlier release replaces the new licence files with its own" \
  '[ ! -e "$share/LICENSE" ] && [ ! -e "$share/NOTICE" ] && [ -f "$share/LICENSE.md" ] && [ -f "$share/LICENSES/PolyForm-Noncommercial-1.0.0.md" ] && [ "$(cat "$share/THIRD_PARTY_NOTICES.md")" = "old THIRD_PARTY_NOTICES.md" ]'
check "a POOLKIT-TERMS.md no release brought stays" '[ "$(cat "$share/POOLKIT-TERMS.md")" = mine ]'

prefix="$root/mark"
share="$prefix/share/pool"
install_from "$prefix" "$(source_folder mark-first first)"
check "an install writes the mark" '[ -f "$share/.installed-by-pool-installer" ] && [ ! -e "$share/.installed-by-mise-sdk-cli-install" ]'
rm "$share/.installed-by-pool-installer"
echo old > "$share/.installed-by-mise-sdk-cli-install"
install_from "$prefix" "$(source_folder mark-upgrade upgrade)"
check "an upgrade replaces the mark of an earlier installer with the new one" \
  '[ -f "$share/.installed-by-pool-installer" ] && [ ! -e "$share/.installed-by-mise-sdk-cli-install" ] && [ "$("$prefix/bin/pool")" = upgrade ]'

[ "$failures" -eq 0 ] || { echo "$failures installer checks failed" >&2; exit 1; }
