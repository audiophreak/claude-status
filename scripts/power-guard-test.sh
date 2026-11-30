#!/usr/bin/env bash
# Power Guard integration test: the real claude-power-guard daemon and claude-status-hook,
# real IOKit assertions verified with `pmset -g assertions`, in an isolated state root.
# The test daemon's assertions carry a distinct name so they are never confused with the
# installed service's. Touches no Claude settings, no launchd state and no other process
# except the ones it starts itself (including one unrelated `caffeinate` it must not disturb).
#
# usage: scripts/power-guard-test.sh            (uses the built bundle, or the debug build)
source "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT" || exit 1

BIN="$APP_BUNDLE/Contents/Helpers"
if [[ ! -x "$BIN/claude-power-guard" ]]; then
  swift build >/dev/null
  BIN="$(swift build --show-bin-path)"
fi
PG="$BIN/claude-power-guard"
HOOK="$BIN/claude-status-hook"
[[ -x "$PG" && -x "$HOOK" ]] || die "build first (scripts/build.sh or swift build)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/claude-power-guard-test.XXXXXX")"
export CLAUDE_STATUS_HOME="$WORK/root"
export CLAUDE_POWER_GUARD_ASSERTION_NAME="Claude Power Guard (integration test $$)"
NAME="$CLAUDE_POWER_GUARD_ASSERTION_NAME"
DAEMON=""
STARTED_PIDS=()
cleanup() {
  set +e   # best effort: some of these processes have already exited
  [[ -n "$DAEMON" ]] && kill "$DAEMON" 2>/dev/null
  for p in "${STARTED_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  wait 2>/dev/null || true
  case "$WORK" in "${TMPDIR:-/tmp}"/claude-power-guard-test.*) rm -r "$WORK" ;; esac
}
trap cleanup EXIT

PASS=0 FAIL=0
check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc"
  else FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$desc"; fi
}

quiet() { "$@" >/dev/null 2>&1; }

# Assertions of a given type held under the test name, by the given PID.
holds() {  # holds TYPE PID
  pmset -g assertions | grep -F "pid $2(" | grep -F "$1 named: \"$NAME\"" >/dev/null
}
held_full() { holds PreventUserIdleDisplaySleep "$DAEMON" && holds PreventUserIdleSystemSleep "$DAEMON"; }
held_none() { ! pmset -g assertions | grep -F "named: \"$NAME\"" >/dev/null; }
held_system_only() { holds PreventUserIdleSystemSleep "$DAEMON" && ! holds PreventUserIdleDisplaySleep "$DAEMON"; }
# Poll until a condition holds (or timeout seconds pass).
until_true() {  # until_true TIMEOUT cmd...
  local t="$1"; shift
  local end=$((SECONDS + t))
  while (( SECONDS < end )); do "$@" && return 0; sleep 0.25; done
  "$@"
}
hook() {  # hook JSON [CLAUDE_PID]
  if [[ -n "${2:-}" ]]; then printf '%s' "$1" | CLAUDE_PID="$2" "$HOOK"; else printf '%s' "$1" | "$HOOK"; fi
}
start_daemon() {
  "$PG" daemon &
  DAEMON=$!
  until_true 10 test -s "$CLAUDE_STATUS_HOME/power/status/state.json" || die "daemon did not publish state"
}

info "Power Guard integration test ($PG)"
"$PG" config set graceSeconds 3 >/dev/null
"$PG" config set reconcileSeconds 2 >/dev/null
"$PG" config set unreportedBackgroundHoldSeconds 4 >/dev/null
"$PG" config set interruptedToolSeconds 3 >/dev/null

# An unrelated caffeinate that must survive everything below.
caffeinate -di -t 900 & UNRELATED=$!
STARTED_PIDS+=("$UNRELATED")

start_daemon
check "idle: no assertions" until_true 5 held_none
check "verify succeeds while idle" quiet "$PG" verify

echo "-- single turn"
hook '{"session_id":"it-a","hook_event_name":"UserPromptSubmit","prompt":"x"}'
check "prompt: display + system assertions owned by the daemon" until_true 3 held_full
check "verify: intended == macOS" quiet "$PG" verify
check "status reports 1 active session" bash -c "\"$PG\" status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d[\"state\"][\"activeSessions\"]==1 else 1)'"
hook '{"session_id":"it-a","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
check "Stop (no background): still held during the grace period" held_full
check "released after grace" until_true 10 held_none

echo "-- background work after the foreground turn"
hook '{"session_id":"it-b","hook_event_name":"UserPromptSubmit","prompt":"x"}'
hook '{"session_id":"it-b","hook_event_name":"Stop","background_tasks":[{"id":"t1","type":"shell","status":"running"}],"session_crons":[]}'
sleep 6
check "Stop with a running background task: still held after the grace period" held_full
hook '{"session_id":"it-b","hook_event_name":"UserPromptSubmit","prompt":"<task-notification>"}'
hook '{"session_id":"it-b","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
check "all background work done: released after grace" until_true 10 held_none

echo "-- missing vs empty background metadata"
hook '{"session_id":"it-c","hook_event_name":"Stop"}'
check "Stop without background_tasks (missing metadata): held" until_true 3 held_full
check "bounded: released after unreportedBackgroundHoldSeconds + grace" until_true 15 held_none

echo "-- concurrent sessions and duplicate / out-of-order events"
hook '{"session_id":"it-d","hook_event_name":"UserPromptSubmit","prompt":"x"}'
hook '{"session_id":"it-e","hook_event_name":"UserPromptSubmit","prompt":"x"}'
hook '{"session_id":"it-e","hook_event_name":"UserPromptSubmit","prompt":"x"}'
check "two sessions: one set of assertions" until_true 3 held_full
check "exactly one display assertion with the test name" bash -c "[[ \$(pmset -g assertions | grep -cF 'PreventUserIdleDisplaySleep named: \"$NAME\"') == 1 ]]"
hook '{"session_id":"it-d","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
sleep 5
check "one session finished, the other still working: held" held_full
hook '{"session_id":"it-e","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
hook '{"session_id":"it-e","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
check "both finished (duplicate Stop): released" until_true 10 held_none

echo "-- Claude process termination (no Stop, no SessionEnd)"
mkdir -p "$WORK/fake"
# A process named exactly "claude" (copies of system binaries are killed by macOS).
printf '#include <unistd.h>\nint main(void){sleep(600);return 0;}\n' > "$WORK/fake/claude.c"
cc -o "$WORK/fake/claude" "$WORK/fake/claude.c"
"$WORK/fake/claude" 600 & FAKE_CLAUDE=$!
STARTED_PIDS+=("$FAKE_CLAUDE")
sleep 0.5
hook '{"session_id":"it-f","hook_event_name":"UserPromptSubmit","prompt":"x"}' "$FAKE_CLAUDE"
check "turn of a live process: held" until_true 3 held_full
kill -9 "$FAKE_CLAUDE" 2>/dev/null || true; wait "$FAKE_CLAUDE" 2>/dev/null || true
check "process killed: released after grace" until_true 12 held_none

echo "-- tool interrupted with Esc (no hook event): detected from the command's processes"
# A fake "claude" that starts a child "command" (sleep 6) on SIGUSR1, like a Bash tool call.
printf '#include <unistd.h>\n#include <signal.h>\nstatic void h(int s){(void)s;if(fork()==0){sleep(6);_exit(0);}}\nint main(void){signal(SIGUSR1,h);for(;;)pause();}\n' > "$WORK/fake/claude2.c"
mkdir -p "$WORK/fake2"
cc -o "$WORK/fake2/claude" "$WORK/fake/claude2.c"
"$WORK/fake2/claude" & FAKE2=$!
STARTED_PIDS+=("$FAKE2")
sleep 0.5
hook '{"session_id":"it-i","hook_event_name":"UserPromptSubmit","prompt":"x"}' "$FAKE2"
hook '{"session_id":"it-i","hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"b1"}' "$FAKE2"
sleep 1.2
kill -USR1 "$FAKE2"
check "Bash tool running: held" until_true 3 held_full
sleep 3.5
check "silent but the command's process is alive: still held" held_full
check "command ended without any hook event (Esc): released after grace" until_true 15 held_none

echo "-- leases"
"$PG" run --label it-run -- sleep 4 &
RUNNER=$!
check "run: held while the command runs" until_true 3 held_full
wait "$RUNNER" || true
check "run: lease released with the command, then grace" until_true 10 held_none
sleep 300 & LEASED=$!
STARTED_PIDS+=("$LEASED")
LEASE_ID="$("$PG" lease acquire --label it-lease --pid "$LEASED" --ttl 1h 2>/dev/null)"
check "lease acquire returns an id" test -n "$LEASE_ID"
check "lease for a live PID: held" until_true 3 held_full
kill "$LEASED" 2>/dev/null || true; wait "$LEASED" 2>/dev/null || true
check "leased process exited: released" until_true 12 held_none
LEASE2="$("$PG" lease acquire --label it-ttl --ttl 3s 2>/dev/null)"
check "lease with TTL: held" until_true 3 held_full
check "lease expired: released and pruned" until_true 12 bash -c "! pmset -g assertions | grep -qF 'named: \"$NAME\"' && [[ ! -e '$CLAUDE_STATUS_HOME/power/leases/$LEASE2.json' ]]"

echo "-- manual hold"
"$PG" hold --for 3s >/dev/null
check "manual hold: held" until_true 3 held_full
check "manual hold expires on its own" until_true 12 held_none
"$PG" hold --until-released >/dev/null
check "manual hold until released: held" until_true 3 held_full
"$PG" release >/dev/null
check "manual release: released after grace" until_true 10 held_none

echo "-- disable / scheduled wakeups"
"$PG" disable >/dev/null
hook '{"session_id":"it-g","hook_event_name":"UserPromptSubmit","prompt":"x"}'
sleep 3
check "disabled: nothing held for work" held_none
"$PG" enable >/dev/null
check "re-enabled: held again" until_true 4 held_full
FAR="$(date -v+2H '+%M %H %d %m *')"
hook "{\"session_id\":\"it-g\",\"hook_event_name\":\"Stop\",\"background_tasks\":[],\"session_crons\":[{\"id\":\"c1\",\"schedule\":\"$FAR\",\"recurring\":false,\"prompt\":\"x\"}]}"
check "wakeup in 2 h: system sleep only after grace (display may sleep)" until_true 12 held_system_only
hook '{"session_id":"it-g","hook_event_name":"SessionEnd","reason":"other"}'
check "session ended: released" until_true 10 held_none

echo "-- service failures"
hook '{"session_id":"it-h","hook_event_name":"UserPromptSubmit","prompt":"x"}'
check "held before the crash" until_true 3 held_full
kill -9 "$DAEMON" 2>/dev/null || true; wait "$DAEMON" 2>/dev/null || true
check "daemon killed: macOS released its assertions at once" until_true 3 held_none
check "verify fails while the daemon is down" bash -c "! \"$PG\" verify >/dev/null"
start_daemon
check "restarted daemon re-acquires for running work" until_true 4 held_full
hook '{"session_id":"it-h","hook_event_name":"Stop","background_tasks":[],"session_crons":[]}'
sleep 1
kill -TERM "$DAEMON" 2>/dev/null || true; wait "$DAEMON" 2>/dev/null || true
check "SIGTERM: assertions released, state marked stopped" bash -c "! pmset -g assertions | grep -qF 'named: \"$NAME\"' && grep -q '\"stopped\"' '$CLAUDE_STATUS_HOME/power/status/state.json'"
start_daemon
check "restart within the grace period keeps holding" until_true 3 held_full
check "then releases when the grace period ends" until_true 10 held_none

echo "-- isolation and hygiene"
check "unrelated caffeinate untouched" kill -0 "$UNRELATED"
check "unrelated caffeinate assertions still present" bash -c "pmset -g assertions | grep -F 'pid $UNRELATED(caffeinate)' >/dev/null"
check "state files are user-only" bash -c "[[ \$(stat -f %Lp '$CLAUDE_STATUS_HOME/power') == 700 && \$(stat -f %Lp '$CLAUDE_STATUS_HOME/power/status/state.json') == 600 ]]"
check "log contains no prompts or session ids" bash -c "! grep -E 'it-[a-h]|prompt' '$CLAUDE_STATUS_HOME/logs/power-guard.log'"
check "hook still silent with the daemon running" bash -c "[[ -z \$(printf '{\"session_id\":\"it-z\",\"hook_event_name\":\"Stop\"}' | \"$HOOK\" 2>&1) ]]"

echo
info "power guard integration: $PASS passed, $FAIL failed"
[[ $FAIL == 0 ]]
