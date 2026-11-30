#!/usr/bin/env bash
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <CHANGELOG.md> <version>" >&2
  exit 64
fi

# The lines under `## <version>` up to the next `## ` heading, without leading or trailing blank lines.
section="$(awk -v heading="## $2" '
  $0 == heading { found = 1; next }
  found && /^## / { exit }
  found { lines[++count] = $0 }
  END {
    first = 1; while (first <= count && lines[first] ~ /^[[:space:]]*$/) first++
    last = count; while (last >= first && lines[last] ~ /^[[:space:]]*$/) last--
    for (i = first; i <= last; i++) print lines[i]
  }
' "$1")"
if [ -z "$section" ]; then
  echo "error: $1 has no notes under \"## $2\"; add them before releasing $2." >&2
  exit 1
fi
printf '%s\n' "$section"
