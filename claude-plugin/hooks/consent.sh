#!/bin/sh
# pool's agreement flags are the person's consent, so a pool command carrying one goes to them in every permission mode.
# Fails open: a reply that cannot be built leaves the decision to the usual permission rules.

input=$(cat)
command=$(printf '%s' "$input" | /usr/bin/plutil -extract tool_input.command raw -o - - 2> /dev/null) || exit 0
case $command in
  *[Pp][Oo][Oo][Ll]*) ;;
  *) exit 0 ;;
esac
flag=""
# Among several commands, pool as a word and a flag as a word are enough to ask: one can write what another runs.
case $command in
  *[\;\|\&\$\`\(\)\<\>]* | *"
"*)
    printf '%s\n' "$command" | grep -Eq '(^|[[:space:];&|(`])([^[:space:];&|(`]*/)?pool([[:space:]]|$)' &&
      flag=$(printf '%s\n' "$command" | grep -Eo '(^|[[:space:]])--(yes|accept-upload|accept-license|ask-again)([[:space:]=]|$)' | head -n 1 | tr -d ' \t=')
    ;;
esac
# What that cannot see: quoted, nested and separated forms.
[ -n "$flag" ] || flag=$(printf '%s\n' "$command" | LC_ALL=C /usr/bin/awk -f "$(dirname "$0")/consent.awk") || exit 0
[ -n "$flag" ] || exit 0

reason="pool's $flag is the person's consent: only they agree to it. Ask them before this runs."
reply=$(printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":""}}' |
  /usr/bin/plutil -replace hookSpecificOutput.permissionDecisionReason -string "$reason" -o - -) || exit 0
printf '%s\n' "$reply"
