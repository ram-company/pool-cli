#!/usr/bin/env bash
set -euo pipefail

repository="ram-company/pool-cli"
# A release stamps its version here (Release/stamp-installer.sh), so its copy installs that release unless POOL_VERSION names another.
release_version=""
archive="pool-macos-arm64.tar.gz"
# pool is the executable of this app: macOS shows a name and an icon only for an app.
app="Pool CLI.app"
# A release is signed with the company's Developer ID: Apple's root, the Developer ID intermediate and leaf, Pool's team.
requirement='anchor apple generic and identifier "day.pool.cli" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "4L59AVMD95"'

fail() {
  echo "error: $*" >&2
  exit 1
}

mark=".installed-by-pool-installer"
# The mark's earlier name, which older copies carry; kept only to find them.
earlier_mark=".installed-by-mise-sdk-cli-install"

# What a release places beside the app; LICENSE.md is the name releases before Apache-2.0 used.
licence_files="LICENSE NOTICE POOLKIT-TERMS.md THIRD_PARTY_NOTICES.md LICENSE.md"

# Whether a folder is the LICENSES an earlier release placed: only its two licence texts, as plain files.
old_licences() {
  local entry
  for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then continue; fi
    case "${entry##*/}" in
      PolyForm-Noncommercial-1.0.0.md | PolyForm-Small-Business-1.0.0.md) [ -f "$entry" ] && [ ! -L "$entry" ] || return 1 ;;
      *) return 1 ;;
    esac
  done
}

# Who signed a copy, as macOS names it: the certificate, "ad hoc", or "nobody" for a copy without a readable signature.
signer() {
  { codesign -dvv "$1" 2>&1 || true; } | awk -F= '/^Authority=/ && !seen++ { name = $2 } /^Signature=adhoc/ { name = "ad hoc" } END { print (name == "" ? "nobody" : name) }'
}

work=""
staging=""
cleanup() {
  if [ -n "$work" ]; then rm -rf "$work"; fi
  if [ -n "$staging" ]; then rm -rf "$staging"; fi
}

# Everything runs from this function, called on the last line: a download cut short runs nothing.
main() {
  [ "$(uname -s)" = "Darwin" ] || fail "pool runs on macOS only."
  # `uname -m` says x86_64 in a shell under Rosetta; this asks the Mac itself.
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ] || fail "pool needs a Mac with Apple silicon."
  local system
  system="$(sw_vers -productVersion)"
  [ "${system%%.*}" -ge 26 ] || fail "pool needs macOS 26 or later; this Mac runs macOS $system."

  local prefix="${POOL_INSTALL_PREFIX:-$HOME/.local}"
  mkdir -p "$prefix/share" "$prefix/bin"
  # Absolute, so the link in bin points at the program from anywhere.
  prefix="$(cd "$prefix" && pwd)"
  trap cleanup EXIT

  local from
  if [ -n "${POOL_INSTALL_FROM:-}" ]; then
    from="$(cd "$POOL_INSTALL_FROM" && pwd)"
  else
    work="$(mktemp -d)"
    local file
    if [ -n "${POOL_INSTALL_ARCHIVE:-}" ]; then
      # A release's archive already on this Mac, with its checksum beside it: checked as a download is.
      for file in "$archive" "$archive.sha256"; do
        cp "$(dirname "$POOL_INSTALL_ARCHIVE")/$file" "$work/$file" || fail "$(dirname "$POOL_INSTALL_ARCHIVE") holds no $file."
      done
    else
      local release
      local version="${POOL_VERSION:-$release_version}"
      if [ -n "$version" ]; then
        release="https://github.com/$repository/releases/download/v${version#v}"
      else
        release="https://github.com/$repository/releases/latest/download"
      fi
      echo "Downloading pool from $release/$archive"
      for file in "$archive" "$archive.sha256"; do
        curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --output "$work/$file" "$release/$file" \
          || fail "Could not download $release/$file."
      done
    fi
    (cd "$work" && shasum -a 256 --check --status "$archive.sha256") || fail "The archive does not match its checksum."
    tar -xzf "$work/$archive" -C "$work"
    from="$work/pool"
    # The check that does not depend on where the archive came from.
    codesign --verify --strict -R="$requirement" "$from/$app" 2>/dev/null \
      || fail "This pool is not signed by Random Access Memories Co., or was changed after it was signed."
  fi
  [ -x "$from/$app/Contents/MacOS/pool" ] || fail "$from holds no $app."

  local destination="$prefix/share/pool"
  local previous="" current bare=""
  if [ -e "$destination/$app" ]; then
    previous="$(signer "$destination/$app")"
  elif [ -f "$destination/pool" ] && [ ! -L "$destination/pool" ]; then
    # An install from before the app: macOS gave that binary its grants by path, so none carry over.
    previous="$(signer "$destination/pool")"
    bare=1
  fi
  current="$(signer "$from/$app")"

  # Licence files beside the app are plain files; anything else at those names is the person's, so stop before any change.
  local licence legacy=""
  for licence in $licence_files; do
    if [ -L "$destination/$licence" ] || { [ -e "$destination/$licence" ] && [ ! -f "$destination/$licence" ]; }; then
      fail "$destination/$licence is not a licence file pool placed. Move it elsewhere and run the installer again; nothing was changed."
    fi
  done
  if [ -d "$destination/LICENSES" ] && [ ! -L "$destination/LICENSES" ] && old_licences "$destination/LICENSES"; then legacy=1; fi
  if [ -d "$from/LICENSES" ] && { [ -e "$destination/LICENSES" ] || [ -L "$destination/LICENSES" ]; } && [ -z "$legacy" ]; then
    fail "$destination/LICENSES is not the licence folder an earlier release placed. Move it elsewhere and run the installer again; nothing was changed."
  fi

  # Copied onto the install's volume first: after this only renames and removals, which a full disk cannot stop.
  staging="$prefix/share/.pool-install.$$"
  rm -rf "$staging"
  mkdir -p "$staging" "$destination"
  cp -R "$from/$app" "$staging/"
  for licence in $licence_files; do
    if [ -f "$from/$licence" ]; then cp "$from/$licence" "$staging/"; fi
  done
  if [ -d "$from/LICENSES" ]; then cp -R "$from/LICENSES" "$staging/LICENSES"; fi

  # A licence file goes only when its replacement arrives (the move below overwrites it); each licence's names go with the other's.
  if [ -f "$from/LICENSE" ]; then
    rm -f "$destination/LICENSE.md"
  elif [ -f "$from/LICENSE.md" ]; then
    # Every Apache release writes these two; POOLKIT-TERMS.md is optional in a release, so it may not be pool's and stays.
    rm -f "$destination/LICENSE" "$destination/NOTICE"
  fi
  if [ -n "$legacy" ] && { [ -f "$from/LICENSE" ] || [ -d "$from/LICENSES" ]; }; then rm -rf "$destination/LICENSES"; fi
  rm -rf "$destination"/*.bundle
  if [ -n "$bare" ]; then rm -f "$destination/pool"; fi
  if [ -e "$destination/$app" ]; then
    # Moved aside by a rename, so a running pool keeps the files it started from until this script ends.
    mv "$destination/$app" "$staging/.previous"
  fi
  local entry
  for entry in "$staging"/*; do
    mv -f "$entry" "$destination/"
  done
  ln -sfn "$destination/$app/Contents/MacOS/pool" "$prefix/bin/pool"
  # `pool uninstall` removes a copy only when this mark says pool's own installer put it there.
  echo "Installed by pool's install script" > "$destination/$mark"
  # Uninstall still accepts the earlier mark, so it goes only once the new one is written.
  if [ -f "$destination/$earlier_mark" ] && [ ! -L "$destination/$earlier_mark" ]; then
    rm -f "$destination/$earlier_mark"
  fi

  echo "Installed $prefix/bin/pool -> $destination/$app (signed: $current)"

  # A loaded service keeps running the old binary, and one that stopped itself on a newer index stays stopped.
  local service serving
  service="gui/$(id -u)/day.pool.index"
  if launchctl print "$service" >/dev/null 2>&1; then
    # The launch agent names the copy it runs; another prefix's copy is not the one just installed.
    serving="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$HOME/Library/LaunchAgents/day.pool.index.plist" 2>/dev/null || true)"
    if [ "$serving" = "$(cd "$destination" && pwd -P)/$app/Contents/MacOS/pool" ]; then
      launchctl kickstart -k "$service"
      echo "Restarted the background indexer ($service) on the new binary"
    else
      echo "The background indexer runs another copy (${serving:-unknown}); \`$prefix/bin/pool service install\` points it at this one"
    fi
  fi

  local changed=""
  if [ -n "$bare" ]; then
    changed="pool now runs inside $app, and macOS keeps what it granted the bare binary for that binary only"
  elif [ -n "$previous" ] && [ "$previous" != "$current" ]; then
    changed="pool was signed by \"$previous\" and is now signed by \"$current\", and macOS keeps its grants for the old signature only"
  fi
  if [ -n "$changed" ]; then
    cat >&2 <<WARNING
warning: $changed.
  Give them again:
    pool permissions request    Photos: click Allow
    Full Disk Access            System Settings > Privacy & Security: remove pool and Pool CLI, then click +,
                                press Cmd-Shift-G and paste $destination/$app
  Until then a pool command run inside Documents, Desktop or Downloads waits on a prompt for that folder.
WARNING
  fi

  case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *) echo "$prefix/bin is not on your PATH. Add it: echo 'export PATH=\"$prefix/bin:\$PATH\"' >> ~/.zprofile, then open a new terminal." ;;
  esac

  echo "pool records anonymous usage counts. \`pool telemetry\` shows what is sent; \`pool telemetry disable\` or DO_NOT_TRACK=1 turns it off."

  if [ -z "$previous" ]; then
    cat <<NEXT
Next:
  pool permissions request    allow Photos access, once
  pool index                  download the model once (about 376 MB) and build the index; after the download, search works with --partial
  pool search "a dog on a beach"
NEXT
  fi
}

main "$@"
