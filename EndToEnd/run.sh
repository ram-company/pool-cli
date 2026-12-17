#!/usr/bin/env bash
set -euo pipefail

pool="$1"
work="$2"

# Seconds per call, and per polling loop for kill and watch (each of those can overrun by one poll and its grace).
# With each call's 10 s of grace these sum to 2,715 s; the retried removal's loop adds 120 s, the four loops'
# overruns 100 s and the watcher's stop 20 s, 2,955 s in all, which must stay under the end-to-end step's timeout-minutes in
# .github/workflows/ci.yml (50 min, 3,000 s), so the script names the hang.
images_deadline=120
version_deadline=30
sources_deadline=30
index_deadline=900
search_deadline=120
export_deadline=30
doctor_deadline=60
change_deadline=30
telemetry_deadline=60
telemetry_status_deadline=15
pipe_deadline=15
kill_deadline=120
resume_deadline=300
watch_deadline=120
poll_deadline=10

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
images="$work/images"
out="$work/out"
mkdir -p "$images" "$out" "$work/data"

export POOL_DATA="$work/data"
export POOL_DATABASE="$work/data/index.sqlite"
export POOL_CONFIG="$work/config.json"

fail() {
  echo "::error::$1" >&2
  exit 1
}

# Runs a command in its own process group for at most <seconds>, then sends the group SIGTERM, SIGKILL
# 10 s later, and exits 142: the copy of itself pool relaunches is in the group, so it cannot outlive the call.
# Ctrl-C and a stop of the script reach only this wrapper, so it stops the group the same way.
bounded() {
  perl -e '
    use POSIX ":sys_wait_h";
    my $seconds = shift;
    my $pid = fork // die "fork: $!";
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!" }
    setpgrp($pid, $pid);
    my $stop = sub {
      my $status = shift;
      kill "TERM", -$pid;
      for (1 .. 10) { last unless kill 0, -$pid; waitpid($pid, WNOHANG); sleep 1 }
      kill "KILL", -$pid;
      waitpid $pid, 0;
      exit $status;
    };
    $SIG{ALRM} = sub { $stop->(142) };
    $SIG{INT} = sub { $stop->(130) };
    $SIG{TERM} = $SIG{HUP} = sub { $stop->(143) };
    alarm $seconds;
    waitpid $pid, 0;
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}

run_pool() {
  local seconds="$1" name="$2"
  shift 2
  local status=0
  bounded "$seconds" "$pool" "$@" < /dev/null > "$out/$name.json" 2> "$out/$name.err" || status=$?
  if [[ "$status" -eq 130 || "$status" -eq 143 ]]; then
    echo "pool $* was stopped" >&2
    exit "$status"
  fi
  if [[ "$status" -ne 0 ]]; then
    cat "$out/$name.err" >&2
    cat "$out/$name.json" >&2
    if [[ "$status" -eq 142 ]]; then
      fail "pool $* did not finish within ${seconds} s and was stopped; its output is above"
    fi
    fail "pool $* exited with $status"
  fi
}

# Reads one JSON document and runs a Python expression on it as `d`; a false result fails the step.
check() {
  local name="$1" expression="$2" message="$3"
  python3 - "$out/$name.json" "$expression" <<'PY' || fail "$message (see $name.json above)"
import json, sys
d = json.load(open(sys.argv[1]))
if not eval(sys.argv[2]):
    print(json.dumps(d, indent=2), file=sys.stderr)
    sys.exit(1)
PY
}

count="$(bounded "$images_deadline" swift "$here/make-images.swift" "$images")" \
  || fail "generating the images failed or took longer than ${images_deadline} s"
[[ "$count" -gt 0 ]] || fail "no images were generated"

run_pool "$version_deadline" version --version
run_pool "$sources_deadline" sources-add sources add "$images"
check sources-add "d['success']" "pool sources add did not succeed"
# Before the first pass the index is empty: doctor says so and offers the pass.
run_pool "$doctor_deadline" doctor-empty doctor
check doctor-empty "any(c['name'] == 'index' and c['status'] == 'warn' and c.get('next', {}).get('command') == 'pool index' for c in d['data']['items'])" "pool doctor did not call an empty index a warning with pool index as its fix"
# A settings file that cannot be read is one failed check whose fix runs as printed: the model and the index are
# read through that file, so they are not checked against it, and `pool config unset` would fail the same way.
printf '{not json' > "$work/broken-config.json"
POOL_CONFIG="$work/broken-config.json" run_pool "$doctor_deadline" doctor-broken-settings doctor
check doctor-broken-settings "[(c['name'], c['status']) for c in d['data']['items'] if c['name'] in ('settings', 'model', 'index')] == [('settings', 'fail')] and next(c for c in d['data']['items'] if c['name'] == 'settings')['next']['command'] == 'pool config path' and d['data']['healthy'] is False" "pool doctor did not report an unreadable settings file once, with a fix that runs"
# A number a pass cannot run with is refused as the line is read. With photos waiting, as here before the first pass,
# `--remote-workers=-1` once ended the pass in a trap; a pass with nothing to embed never got that far.
refused=0
bounded "$pipe_deadline" "$pool" index --remote-workers=-1 < /dev/null > "$out/workers.json" 2> "$out/workers.err" || refused=$?
[[ "$refused" -eq 64 ]] || { cat "$out/workers.err" >&2; fail "pool index --remote-workers=-1 exited with $refused, not 64"; }
check workers "d['error']['code'] == 'query.invalid_argument' and '--remote-workers' in d['error']['message']" "pool index --remote-workers=-1 was not refused as an invalid argument"
run_pool "$index_deadline" index index
check index "d['success'] and d['data']['index']['embedded'] == $count" "pool index did not embed all $count images"
check index "d['data']['index']['failed'] == 0 and d['data']['index']['progress']['failed'] == 0" "pool index failed on some images"
check index "d['data']['index']['progress']['embedded'] == d['data']['index']['progress']['total'] == $count" "the index does not hold every image"
# A failed download of the head is only a warning to pool index, so its absence is named here; it is placed only once its hash matches.
[[ -f "$POOL_DATA/photo-categories.json" ]] || { cat "$out/index.err" >&2; fail "pool index did not install the photo category head"; }

run_pool "$search_deadline" search search "a red circle" --limit 3
check search "len(d['data']['matches']) > 0" "pool search returned no matches"
check search "d['data']['matches'][0]['id'].endswith('/red-circle.png')" "the best match for a red circle is not red-circle.png"

# Each copy is named and reported for its own photo, in the order asked: an optimized build once gave every one the first id.
exported=()
while IFS= read -r id; do exported+=("$id"); done < <(python3 -c "import json, sys; print('\n'.join(m['id'] for m in reversed(json.load(open(sys.argv[1]))['data']['matches'])))" "$out/search.json")
[[ "${#exported[@]}" -eq 3 ]] || fail "the search for a red circle did not give three photos to export"
run_pool "$export_deadline" export export "${exported[@]}" --out "$work/exported" --no-icloud
check export "d['schema'] == 'pool.export/1' and not d['data']['failed']" "pool export failed on a photo on this Mac"
check export "[f['id'] for f in d['data']['files']] == $(python3 -c "import json, sys; print(json.dumps(sys.argv[1:]))" "${exported[@]}")" "pool export did not report each photo under its own id, in the order asked"
check export "all(f['path'].endswith('_' + f['id'].rsplit('/', 1)[-1].rsplit('.', 1)[0] + '.jpg') for f in d['data']['files'])" "pool export did not name each copy after its own photo"
check export "len({open(f['path'], 'rb').read() for f in d['data']['files']}) == 3" "pool export wrote the same picture for different photos"

# What telemetry would record for a search, printed and never kept: the command, the names of its
# options and how it ended. Nothing typed may be in it: not the text, a value, a name, a place or a path.
# The search itself is refused, since the index knows no such person: 64, and anything else is named here.
searched=0
bounded "$telemetry_deadline" env POOL_TELEMETRY_DEBUG=1 "$pool" search "a red circle" --limit 3 \
  --caption privatecaption --person privateperson --near 41.7151,44.8271 < /dev/null > /dev/null 2> "$out/telemetry.err" || searched=$?
if [[ "$searched" -eq 130 || "$searched" -eq 143 ]]; then exit "$searched"; fi
[[ "$searched" -ne 142 ]] || fail "the search that prints its telemetry event did not finish within ${telemetry_deadline} s and was stopped"
[[ "$searched" -eq 64 ]] || { cat "$out/telemetry.err" >&2; fail "the search that prints its telemetry event exited with $searched, not 64"; }
python3 - "$out/telemetry.err" "$work" <<'PY' || fail "the telemetry event for a search holds more than the command and its option names"
import json, sys
lines = [line for line in open(sys.argv[1]) if line.startswith("telemetry: ")]
assert len(lines) == 1, f"expected one telemetry line, got {len(lines)}"
event = json.loads(lines[0][len("telemetry: "):])
fields = {"architecture", "command", "exitCode", "id", "interactive", "milliseconds", "options", "outcome", "system", "time", "version"}
assert set(event) == fields, f"fields changed: {sorted(set(event) ^ fields)}"
assert event["command"] == "search", event["command"]
assert event["options"] == ["--caption", "--limit", "--near", "--person"], event["options"]
for typed in ["red circle", "privatecaption", "privateperson", "41.7151", "44.8271", sys.argv[2], "red-circle"]:
    assert typed not in lines[0], f"the event holds what was typed: {typed}"
PY

# This build was never installed, so it records nothing. CI and the opt-outs are taken away for these two
# calls, or they would be the reason and the layout check would never be reached.
# Should the check ever fail, the event goes to a port nothing listens on, never to the real collector.
(
  unset CI DO_NOT_TRACK POOL_TELEMETRY POOL_TELEMETRY_DEBUG
  export POOL_TELEMETRY_URL="http://127.0.0.1:9/v1/events"
  run_pool "$telemetry_status_deadline" telemetry-status telemetry status
  check telemetry-status "d['data']['enabled'] is False and d['data']['off'] == 'not_installed'" "a build that was never installed does not say telemetry is off for that reason"
  run_pool "$telemetry_status_deadline" telemetry-sources sources
)
[[ ! -e "$work/data/telemetry.json" ]] || fail "a build that was never installed recorded telemetry"

# A reader that leaves early costs the rest of the output, never the command: it ends as it would have,
# without a word on stderr. The document is larger than a pipe holds, so pool is still writing when head goes.
closed=0
bounded "$pipe_deadline" "$pool" commands --json < /dev/null 2> "$out/pipe.err" | head -c 64 > /dev/null || closed=$?
[[ "$closed" -eq 0 ]] || fail "pool whose reader left after 64 bytes exited with $closed, not 0"
[[ ! -s "$out/pipe.err" ]] || fail "pool whose reader left wrote to stderr: $(head -c 200 "$out/pipe.err")"
# The same for stderr: a refusal printed to a reader that is already gone is still exit 64, not a crash.
closed=0
{ sleep 1; bounded "$pipe_deadline" "$pool" search --format table --no-such-option < /dev/null; } 2>&1 > /dev/null | true || closed=$?
[[ "$closed" -eq 64 ]] || fail "pool refusing a line with nobody reading stderr exited with $closed, not 64"

# A folder is only read: even with the person's agreement a delete is refused and the file stays.
picture="$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['data']['matches'][0]['id'])" "$out/search.json")"
refused=0
bounded "$change_deadline" "$pool" delete "$picture" --yes < /dev/null > "$out/delete.json" 2> "$out/delete.err" || refused=$?
[[ "$refused" -eq 64 ]] || fail "pool delete on a folder's photo exited with $refused, not 64"
check delete "d['error']['code'] == 'change.unsupported'" "pool delete on a folder's photo was not refused as unsupported"
[[ -f "$picture" ]] || fail "pool delete removed a file from a folder source"

# Without Photos access only these checks can pass; photos, people, binary and service depend on the Mac.
run_pool "$doctor_deadline" doctor doctor
check doctor "d['schema'] == 'pool.doctor/1'" "pool doctor did not print a pool.doctor/1 document"
check doctor "{c['name']: c['status'] for c in d['data']['items']}.get('model') == 'ok'" "pool doctor does not see the model"
check doctor "any(c['name'] == 'index' and c['status'] == 'ok' and c['detail'].startswith('$count photos') for c in d['data']['items'])" "pool doctor does not see the complete index"
check doctor "{c['name']: c['status'] for c in d['data']['items']}.get('places') == 'ok'" "pool doctor's places check failed"
check doctor "not any(c['name'] == 'settings' for c in d['data']['items'])" "pool doctor cannot read the settings"
# A fix that writes or needs the person says so: an agent follows next. With nobody named, doctor's people check
# suggests `pool index --people` or Full Disk Access, whichever this Mac's grants call for, and either is marked.
check doctor "any(c['name'] == 'people' and c.get('next', {}).get('writes') is True and c['next'] in d.get('next', []) for c in d['data']['items'])" "pool doctor's people fix is missing, not marked, or not in its next"
check doctor "all(n.get('writes') is True for n in d.get('next', []) + [c['next'] for c in d['data']['items'] if 'next' in c] if n['command'].split()[:2] in (['pool', 'index'], ['pool', 'service'], ['pool', 'permissions']) or n['command'].split()[0] != 'pool')" "pool doctor suggests a command that writes or needs the person without marking it"

# A pass killed outright goes on where it stopped when pool index runs again: nothing it committed is lost or
# embedded again, nothing fails, and only the batches in flight at the kill are embedded twice. A second index of
# its own beside the first, with the same model: many copies of the images, so the kill lands while the pass embeds.
copies="$work/copies"
mkdir -p "$copies"
for n in $(seq 1 400); do mkdir "$copies/$n" && cp "$images"/*.png "$copies/$n/"; done
total=$((400 * count))
export POOL_DATABASE="$work/killed/index.sqlite"
run_pool "$sources_deadline" killed-sources sources add "$copies"
perl -e 'setpgrp(0, 0); exec @ARGV' "$pool" index < /dev/null > "$out/killed.json" 2> "$out/killed.err" &
group=$!
embedded=0
stop_at=$((SECONDS + kill_deadline))
while (( SECONDS < stop_at )); do
  embedded="$(bounded "$poll_deadline" "$pool" status --format json < /dev/null 2> /dev/null | python3 -c "import json, sys; print(json.load(sys.stdin)['data']['index']['embedded'])" 2> /dev/null || echo 0)"
  [[ "$embedded" -gt 0 ]] && break
  kill -0 "$group" 2> /dev/null || break
  sleep 0.2
done
kill -KILL -"$group" 2> /dev/null || true
wait "$group" 2> /dev/null || true
[[ "$embedded" -gt 0 ]] || { cat "$out/killed.err" >&2; fail "the pass to kill embedded nothing within ${kill_deadline} s"; }
run_pool "$doctor_deadline" killed-status status
check killed-status "0 < d['data']['index']['embedded'] < $total" "the pass was not killed partway: it had embedded none or all of $total"
check killed-status "d['data'].get('indexerPID') is None" "the killed pass still holds the index lock"
committed="$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['data']['index']['embedded'])" "$out/killed-status.json")"
run_pool "$resume_deadline" resumed index
check resumed "d['data']['index']['failed'] == 0 and d['data']['index']['progress']['failed'] == 0" "the pass after the kill failed on some images"
# The files are as they were, so the rest is all there is to embed: a pass that started over would embed every image again.
check resumed "d['data']['index']['embedded'] == $total - $committed" "the pass after the kill did not embed exactly the $((total - committed)) images the killed pass left"
check resumed "d['data']['index']['progress']['embedded'] == d['data']['index']['progress']['total'] == $total" "the pass after the kill did not finish the index"

# A watcher works from the sources the index names at each pass: a folder removed while it runs stays gone,
# and one added meanwhile is read. A third index of its own, one image a folder.
export POOL_DATABASE="$work/watched/index.sqlite"
for folder in red-circle blue-square green-triangle; do
  mkdir -p "$work/watched/$folder" && cp "$images/$folder.png" "$work/watched/$folder/"
done
run_pool "$sources_deadline" watched-add-1 sources add "$work/watched/red-circle"
run_pool "$sources_deadline" watched-add-2 sources add "$work/watched/blue-square"
# The names of the files the index holds, sorted, on one line.
indexed() {
  bounded "$poll_deadline" "$pool" search --sort newest --partial --format ids < /dev/null 2> /dev/null | sed 's|.*/||' | sort | tr '\n' ' ' | sed 's/ $//'
}
# Waits until the index holds exactly the files named, and prints what it holds when the wait ends.
indexed_until() {
  local held="" stop_at=$((SECONDS + watch_deadline))
  while (( SECONDS < stop_at )); do
    held="$(indexed)"
    [[ "$held" == "$1" ]] && break
    kill -0 "$group" 2> /dev/null || break
    sleep 0.2
  done
  echo "$held"
}
perl -e 'setpgrp(0, 0); exec @ARGV' "$pool" index --watch --interval 2 < /dev/null > "$out/watched.json" 2> "$out/watched.err" &
group=$!
first="$(indexed_until "blue-square.png red-circle.png")"
after="$first"
if [[ "$first" == "blue-square.png red-circle.png" ]]; then
  gone="$(python3 -c "import json, sys; print(next(i['id'] for i in json.load(sys.stdin)['data']['items'] if i['id'].endswith('/blue-square')))" < <(bounded "$sources_deadline" "$pool" sources --format json < /dev/null))"
  # `pool sources remove` does not wait for a pass that is running: it is tried again.
  stop_at=$((SECONDS + watch_deadline))
  while (( SECONDS < stop_at )); do
    bounded "$sources_deadline" "$pool" sources remove "$gone" < /dev/null > "$out/watched-remove.json" 2> "$out/watched-remove.err" && break
    grep -q '"indexing.busy"' "$out/watched-remove.json" || break
    sleep 0.5
  done
  bounded "$sources_deadline" "$pool" sources add "$work/watched/green-triangle" < /dev/null > "$out/watched-add-3.json" 2> "$out/watched-add-3.err" || true
  after="$(indexed_until "green-triangle.png red-circle.png")"
fi
# SIGTERM (launchd's stop, `timeout`) ends a watcher as Ctrl-C does: its wait is cancelled, a JSON reader gets the
# cancelled error, and the exit is the signal's own 143.
kill -TERM -"$group" 2> /dev/null || true
# Killed outright, which shows as 137, if it outlives the 10 s pool gives a stop before it ends the process itself.
(sleep $((2 * poll_deadline)) && kill -KILL -"$group" 2> /dev/null) &
killer=$!
stopped=0
wait "$group" 2> /dev/null || stopped=$?
kill "$killer" 2> /dev/null || true
wait "$killer" 2> /dev/null || true
[[ "$first" == "blue-square.png red-circle.png" ]] || { cat "$out/watched.err" >&2; fail "the watcher did not index its two folders within ${watch_deadline} s: the index holds '$first'"; }
[[ "$after" == "green-triangle.png red-circle.png" ]] || { cat "$out/watched.err" "$out/watched-remove.err" "$out/watched-add-3.err" >&2; fail "a watcher whose folder was removed and another added holds '$after' after ${watch_deadline} s, not the kept and the added folder's images"; }
[[ "$stopped" -eq 143 ]] || { cat "$out/watched.err" >&2; fail "the watcher stopped by SIGTERM exited with $stopped, not 143"; }
python3 - "$out/watched.json" <<'PY' || fail "the watcher stopped by SIGTERM did not end its output with the cancelled error document"
import json, sys
text = open(sys.argv[1]).read()
decoder, at, last = json.JSONDecoder(), 0, None
while at < len(text.rstrip()):
    while text[at].isspace(): at += 1
    last, at = decoder.raw_decode(text, at)
sys.exit(0 if last and last.get("schema") == "pool.error/1" and last["error"]["code"] == "cancelled" else 1)
PY
run_pool "$sources_deadline" watched-sources sources
check watched-sources "sorted(i['id'].rsplit('/', 1)[-1] for i in d['data']['items']) == ['green-triangle', 'red-circle']" "the watcher brought back a source that was removed"
export POOL_DATABASE="$work/data/index.sqlite"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  python3 - "$out" >> "$GITHUB_STEP_SUMMARY" <<'PY'
import json, sys
out = sys.argv[1]
index = json.load(open(f"{out}/index.json"))["data"]["index"]
search = json.load(open(f"{out}/search.json"))["data"]["matches"]
doctor = json.load(open(f"{out}/doctor.json"))["data"]["items"]
print("### pool end to end")
print(f"- indexed {index['embedded']} generated images in {index['seconds']:.1f} s, {index['failed']} failed")
print(f"- `pool search \"a red circle\"` ranked first: `{search[0]['id'].rsplit('/', 1)[-1]}`")
print("- `pool doctor`: " + ", ".join(f"{c['name']} {c['status']}" for c in doctor))
PY
fi
echo "pool end to end passed: $count images indexed and searched"
