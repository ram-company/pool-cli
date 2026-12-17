#!/bin/sh
# Claude Code PreToolUse hook for the Bash tool. pool's agreement flags are the person's consent: an agent never
# adds them on its own. A command that runs pool with one of them goes to the person as a question, also in auto
# mode, where a rule could otherwise let it through. Fails open: a reply that cannot be built leaves the decision
# to the usual permission rules.

input=$(cat)
command=$(printf '%s' "$input" | /usr/bin/plutil -extract tool_input.command raw -o - - 2> /dev/null) || exit 0
case $command in
  *pool*) ;;
  *) exit 0 ;;
esac
# pool where a command starts (a line start, or after ; & | ( or a backtick), possibly by its path.
printf '%s\n' "$command" | grep -Eq '(^|[;&|(`])[[:space:]]*([^[:space:];&|(]*/)?pool([[:space:]]|$)' || exit 0
flag=$(printf '%s\n' "$command" | grep -Eo '(^|[[:space:]])--(yes|accept-upload|accept-license|ask-again)([[:space:]=]|$)' | head -n 1 | tr -d ' \t=')
[ -n "$flag" ] || exit 0

reason="pool's $flag is the person's consent: only they agree to it. Ask them before this runs."
reply=$(printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":""}}' |
  /usr/bin/plutil -replace hookSpecificOutput.permissionDecisionReason -string "$reason" -o - -) || exit 0
printf '%s\n' "$reply"
