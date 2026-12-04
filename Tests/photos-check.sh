#!/usr/bin/env bash
set -euo pipefail

# Found before the folder changes below, so a relative path still names the binary.
pool="$(command -v -- "${POOL:-pool}")" || { printf 'No pool at "%s". Build and install it from source as AGENTS.md describes ("Build and install"), or set POOL.\n' "${POOL:-pool}" >&2; exit 1; }
[[ "$pool" == /* ]] || pool="$PWD/$pool"
wait="${POOL_CHECK_WAIT:-120}"
stamp="$(date +%H%M%S)"
first_album="pool check $stamp A"
second_album="pool check $stamp B"

# A pool started inside Documents waits on a folder prompt, and a checkout often lives there.
work="$(mktemp -d)"
cd "$work"
trap 'rm -rf "$work"' EXIT
failed=0
# Set once a question went unanswered: it stays on the screen, so no further one is asked over it.
unanswered=0

say() { printf '%s\n' "$*"; }

# Runs pool with the words after the expression, and checks that Python expression on its JSON as `d`.
# A failure prints pool's error or the kind of document it got, never the document: that may describe a photo.
check() {
  local name="$1" expression="$2"
  shift 2
  "$pool" "$@" --json < /dev/null > "$work/out.json" 2> "$work/err.txt" || true
  if python3 - "$work/out.json" "$expression" > "$work/why.txt" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("pool printed no JSON document")
    sys.exit(1)
try:
    if eval(sys.argv[2]):
        sys.exit(0)
except Exception:
    pass
error = d.get("error") if isinstance(d, dict) else None
if isinstance(error, dict):
    print(f"{error.get('code')}: {error.get('message')}")
else:
    print(f"a {d.get('schema', 'document') if isinstance(d, dict) else 'document'} that does not hold: {sys.argv[2]}")
sys.exit(1)
PY
  then
    say "ok    $name"
  else
    say "FAIL  $name"
    say "      $(cat "$work/why.txt")"
    failed=1
  fi
}

# A value out of the last JSON; nothing when it is not there, which the check before it has already said.
value() {
  python3 -c "import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$work/out.json" "$1" 2> /dev/null || true
}

# A check that makes macOS ask the person. Skipped once an earlier question went unanswered: that one is
# still on the screen and still acts on a later answer, so a new question would be answered for the wrong one.
asked() {
  local instruction="$1" name="$2"
  shift
  if [[ "$unanswered" -eq 1 ]]; then
    say "SKIP  $name: an earlier question is still on the screen"
    return
  fi
  say "$instruction"
  check "$@" --yes --wait "$wait"
  if [[ "$(value "d['error']['code']")" == change.unanswered ]]; then unanswered=1; fi
}

# Runs a command pool itself printed, such as an undo, with this pool.
printed() {
  local name="$1" expression="$2" command="$3"
  if [[ "$command" != pool\ * ]]; then
    say "FAIL  $name: \"$command\" is not a pool command"
    failed=1
    return
  fi
  eval "check \"\$name\" \"\$expression\" ${command#pool }"
}

say "This changes your Photos library. It makes two albums, \"$first_album\" and \"$second_album\","
say "from two screenshots, marks one a favourite and takes that back, then asks macOS to delete the albums."
say "macOS will ask you three times: click Delete, then Don't Allow, then Delete."
if [[ "${POOL_CHECK_DELETE_PHOTO:-}" == 1 ]]; then
  say "It also deletes one of the two screenshots, to Recently Deleted: macOS asks once more; click Delete."
fi
say

check "Photos access is given" "d['data']['access'] == 'authorized'" permissions status
[[ "$failed" -eq 0 ]] || exit 1

"$pool" search --screenshot --limit 20 --json < /dev/null > "$work/found.json"
python3 - "$work/found.json" > "$work/ids.txt" <<'PY'
import json, sys
matches = json.load(open(sys.argv[1]))["data"]["matches"]
print("\n".join([m["id"] for m in matches if not m.get("favorite") and not m.get("isFavorite")][:2]))
PY
first="$(sed -n 1p "$work/ids.txt")"
second="$(sed -n 2p "$work/ids.txt")"
if [[ -z "$first" || -z "$second" ]]; then
  say "FAIL  two screenshots that are not favourites: the index has fewer"
  exit 1
fi

check "an album is made with one photo" "d['data']['applied'] and d['data']['changed'] == 1" albums create "$first_album" "$first"
album_a="$(value "d['data']['album']['id']")"
check "adding two photos adds the one that was not there" "d['data']['changed'] == 1 and d['data']['unchanged'] == 1" albums add "$album_a" "$first" "$second"
first_album="$first_album renamed"
check "the album is renamed, by id" "d['data']['applied'] and d['data']['album']['title'] == '$first_album'" albums rename "$album_a" "$first_album"
check "a photo leaves the album, by title" "d['data']['changed'] == 1" albums remove "$first_album" "$first"
check "an empty album is made" "d['data']['applied'] and d['data']['changed'] == 0" albums create "$second_album"
album_b="$(value "d['data']['album']['id']")"
check "a photo moves between the albums" "d['data']['changed'] == 1 and len(d['data']['undo']) == 2" albums move "$album_a" "$album_b" "$second"
back="$(value "d['data']['undo'][0]")"
out="$(value "d['data']['undo'][1]")"
printed "the move's undo puts it back" "d['data']['changed'] == 1" "$back"
printed "the move's undo takes it out again" "d['data']['changed'] == 1" "$out"
check "the listing agrees" "{i['id']: i['photos'] for i in d['data']['items']}.get('$album_a') == 1 and {i['id']: i['photos'] for i in d['data']['items']}.get('$album_b') == 0" albums
check "a favourite is set" "d['data']['changed'] == 1 and len(d['data']['undo']) == 1" favorite "$second"
printed "its undo clears it" "d['data']['changed'] == 1" "$(value "d['data']['undo'][0]")"
check "a delete only says what it would do" "d['data']['applied'] is False" delete "$first" "$second"
check "a hide only says what it would do" "d['data']['applied'] is False" hide "$first"
check "an album delete only says what it would do" "d['data']['applied'] is False" albums delete "$album_a"

say
asked "macOS asks now: click Delete." "an album goes when you say Delete" "d.get('success') is True and d['data']['applied']" albums delete "$album_b"
asked "macOS asks again: click Don't Allow." "an album stays when you say Don't Allow" "d.get('error', {}).get('code') == 'change.declined'" albums delete "$album_a"
asked "macOS asks a last time: click Delete." "the album you kept goes on your yes" "d.get('success') is True and d['data']['applied']" albums delete "$album_a"

if [[ "${POOL_CHECK_DELETE_PHOTO:-}" == 1 ]]; then
  asked "macOS asks about one screenshot: click Delete. It goes to Recently Deleted." "a photo goes when you say Delete" "d.get('success') is True and d['data']['changed'] == 1" delete "$first"
  if [[ "$unanswered" -eq 0 ]]; then
    check "the index no longer holds it" "d.get('error', {}).get('code') == 'not_found'" show "$first"
  fi
fi

say
if [[ "$unanswered" -eq 1 ]]; then
  say "A question from macOS went unanswered and is still on the screen: what you answer there still happens."
  failed=1
fi
# Photos' own word that an album went is each delete's answer above. This is the index's side:
# it must no longer list them, and a listing that cannot be read fails the run.
check "the albums can be listed" "isinstance(d['data']['items'], list)" albums
left="$(value "', '.join(i['title'] for i in d['data']['items'] if i['title'].startswith('pool check $stamp'))")"
if [[ -n "$left" ]]; then
  say "Still listed by pool: $left. If Photos shows them too, delete them with \`pool albums delete <title> --yes\`, or there; \`pool index\` reads the library again."
  failed=1
fi
if [[ "$failed" -eq 0 ]]; then say "Every check passed."; else say "Some checks failed; what each got is above."; fi
exit "$failed"
