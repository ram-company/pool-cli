#!/usr/bin/env bash
set -euo pipefail

folder="$(cd "$(dirname "$0")/.." && pwd)"
installer="$folder/install.sh"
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

prefix="$root/unsigned"
install_from "$prefix" "$(source_folder unsigned-first first)"
rm -rf "$prefix/share/pool/$app/Contents/_CodeSignature"
printf '#!/bin/sh\necho damaged\n' > "$prefix/share/pool/$app/Contents/MacOS/pool"
codesign --remove-signature "$prefix/share/pool/$app" 2> /dev/null || true
check "a copy without a signature is replaced" \
  'install_from "$prefix" "$(source_folder unsigned-new new)" && [ "$("$prefix/bin/pool")" = new ]'

prefix="$root/piped"
POOL_INSTALL_PREFIX="$prefix" POOL_INSTALL_FROM="$(source_folder piped-new piped)" bash < "$installer" > "$root/out.txt" 2>&1
check "the installer works read from stdin, as a download runs it" '[ "$("$prefix/bin/pool")" = piped ]'

# A command line without its comment or description.
steps() { sed -E 's/^ +//; s/ +#.*$//; s/  .*$//'; }
readme_steps="$(awk '/^## Quick start/ { section = 1 } section && /^```bash/ { block = 1; next } block && /^```/ { exit } block' "$folder/README.md" | steps)"
cask_steps="$(awk '/caveats <<~EOS/ { inside = 1; next } /^ *EOS/ { inside = 0 } inside && /^      pool /' "$folder/Release/pool.rb" | steps)"
installer_steps="$(awk '/^Next:/ { inside = 1; next } inside && /^  pool /' "$root/out.txt" | steps)"
check "the README, the cask and the installer give the same first steps" \
  '[ -n "$readme_steps" ] && [ "$readme_steps" = "$cask_steps" ] && [ "$readme_steps" = "$installer_steps" ]'

# A release carries its own installer, so a later change to the default branch never reaches someone installing that release.
# pool.day/cli/install redirects to the latest release's copy.
installer_urls="$(grep -ohE 'https://[^ `"<>)]*(install\.sh|/cli/install)' "$installer" "$folder/README.md" "$folder/AGENTS.md" "$folder/.docs/"*.md "$folder/Release/pool.rb" || true)"
check "every link to the installer is a release's copy" \
  '[ -n "$installer_urls" ] && ! grep -vqE "^(https://github\.com/ram-company/pool-cli/releases/(latest/download|download/v[0-9][0-9.]*)/install\.sh|https://pool\.day/cli/install)$" <<< "$installer_urls"'

# A curl that records what it was asked for and fails, so no download happens.
mkdir -p "$root/fake-bin"
printf '#!/bin/sh\necho "$*" >> "%s/curl.log"\nexit 22\n' "$root" > "$root/fake-bin/curl"
chmod +x "$root/fake-bin/curl"
asked() { : > "$root/curl.log"; PATH="$root/fake-bin:$PATH" POOL_INSTALL_PREFIX="$root/stamp" "$@" bash "$root/stamped.sh" > /dev/null 2>&1 || true; cat "$root/curl.log"; }
"$folder/Release/stamp-installer.sh" 9.8.7 "$root/stamped.sh" > /dev/null
check "a release's copy of the installer differs only in its version" \
  '[ "$(diff "$installer" "$root/stamped.sh" | grep -c "^[<>]")" = 2 ] && grep -qx "release_version=\"9.8.7\"" "$root/stamped.sh"'
check "and downloads that release, not the latest" \
  'asked env | grep -q "releases/download/v9.8.7/pool-macos-arm64.tar.gz" && ! asked env | grep -q latest'
check "unless POOL_VERSION names another" 'asked env POOL_VERSION=1.0.0 | grep -q "releases/download/v1.0.0/"'
check "an unstamped installer still downloads the latest" \
  'cp "$installer" "$root/stamped.sh" && asked env | grep -q "releases/latest/download/"'
check "a version that is not one is refused" '! "$folder/Release/stamp-installer.sh" "1.0; rm" "$root/bad.sh" 2> /dev/null'

[ "$failures" -eq 0 ] || { echo "$failures installer checks failed" >&2; exit 1; }
