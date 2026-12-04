#!/usr/bin/env bash
set -euo pipefail

folder="$(cd "$(dirname "$0")/.." && pwd)"
notes="$folder/Release/notes.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
failures=0

check() {
  if eval "$2" > "$root/out.txt" 2>&1; then echo "ok: $1"; else echo "FAILED: $1" >&2; sed 's/^/  /' "$root/out.txt" >&2; failures=$((failures + 1)); fi
}
# Passes when the command fails and its output says why.
refuses() {
  if ! eval "$2" > "$root/out.txt" 2>&1 && grep -qF "$3" "$root/out.txt"; then echo "ok: $1"; else echo "FAILED: $1" >&2; sed 's/^/  /' "$root/out.txt" >&2; failures=$((failures + 1)); fi
}

changelog="$root/CHANGELOG.md"
printf '# Changelog\n\nIntro.\n\n## 1.1.0\n\n- New.\n- Also new.\n\n## 1.0.0\n\n- First.\n' > "$changelog"
check "a version's notes are the lines of its section" '[ "$("$notes" "$changelog" 1.1.0)" = "$(printf -- "- New.\n- Also new.")" ]'
check "the last section ends at the end of the file" '[ "$("$notes" "$changelog" 1.0.0)" = "- First." ]'
refuses "a version without a section fails" '"$notes" "$changelog" 1.2.0' 'no notes under "## 1.2.0"'
printf '## 2.0.0\n\n## 1.0.0\n\n- First.\n' > "$changelog"
refuses "an empty section fails" '"$notes" "$changelog" 2.0.0' 'no notes under "## 2.0.0"'
check "the changelog has notes for the version being built" \
  '"$notes" "$folder/CHANGELOG.md" "$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$folder/Sources/pool/Info.plist")"'

[ "$failures" -eq 0 ] || { echo "$failures release checks failed" >&2; exit 1; }
