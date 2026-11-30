#!/usr/bin/env bash
set -uo pipefail

if [ $# -lt 2 ] || [ $# -gt 3 ] || { [ $# -eq 3 ] && [ "$3" != --published-ok ]; }; then
  echo "usage: GH_TOKEN=… $0 <owner/repository> <tag> [--published-ok]" >&2
  exit 64
fi

if answer="$(gh release view "$2" --repo "$1" --json isDraft --jq .isDraft 2>&1)"; then
  if [ "$answer" = "true" ]; then
    echo draft
    exit 0
  fi
  if [ "${3:-}" = --published-ok ]; then
    echo published
    exit 0
  fi
  echo "error: $2 is already published on $1; a published release is never replaced. Raise the version first." >&2
  exit 1
fi
# Anything but GitHub's plain "not found" fails: a published release is never replaced on a guess.
if [ "$answer" = "release not found" ]; then
  echo absent
  exit 0
fi
echo "error: could not tell whether $2 exists on $1: $answer" >&2
exit 1
