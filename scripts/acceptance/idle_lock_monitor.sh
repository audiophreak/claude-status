#!/bin/sh
# Idle / screen-saver / screen-lock monitor for the Power Guard end-to-end test.
# Samples every INTERVAL seconds for DURATION seconds and appends one JSON line per sample:
#   hid_idle_s  seconds since the last keyboard/mouse input (IOHIDSystem HIDIdleTime)
#   locked      the console session reports CGSSessionScreenIsLocked
#   saver       ScreenSaverEngine is running
#   display_assertions / system_assertions   system-wide PreventUserIdle{Display,System}Sleep
#   guard_display / guard_system             held by an assertion named "Claude Power Guard"
#   other_display_owners                     other processes holding PreventUserIdleDisplaySleep
#   display_asleep  CGDisplayIsAsleep for the main display
#   lid_closed      AppleClamshellState (closed with an external display = clamshell mode)
#   power           AC or Battery
#   sleep_count     pmset "Sleep Count" (an increase means the Mac slept between samples)
#   workloads       Power Guard workloads as kind:ref (from claude-power-guard status --json)
# Reads state only; generates no input and changes no setting.
# usage: idle_lock_monitor.sh OUT.jsonl DURATION_SECONDS [INTERVAL_SECONDS]
OUT="$1"; DURATION="${2:-4500}"; INTERVAL="${3:-30}"
PG="${CLAUDE_POWER_GUARD:-$HOME/Library/Application Support/ClaudeStatus/bin/claude-power-guard}"
[ -n "$OUT" ] || { echo "usage: $0 OUT.jsonl DURATION [INTERVAL]" >&2; exit 64; }
END=$(( $(date +%s) + DURATION ))
while [ "$(date +%s)" -lt "$END" ]; do
  now=$(date +%s)
  idle=$(ioreg -c IOHIDSystem -d 4 | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}')
  locked=false
  ioreg -n Root -d1 -a | plutil -extract IOConsoleUsers.0.CGSSessionScreenIsLocked raw -o - - 2>/dev/null | grep -q true && locked=true
  saver=false
  pgrep -x ScreenSaverEngine >/dev/null 2>&1 && saver=true
  a=$(pmset -g assertions)
  disp=$(printf '%s\n' "$a" | awk '/^ *PreventUserIdleDisplaySleep/ {print $2; exit}')
  sys=$(printf '%s\n' "$a" | awk '/^ *PreventUserIdleSystemSleep/ {print $2; exit}')
  gd=false; gs=false
  printf '%s\n' "$a" | grep -F 'PreventUserIdleDisplaySleep named: "Claude Power Guard"' >/dev/null && gd=true
  printf '%s\n' "$a" | grep -F 'PreventUserIdleSystemSleep named: "Claude Power Guard"' >/dev/null && gs=true
  others=$(printf '%s\n' "$a" | grep -F 'PreventUserIdleDisplaySleep named:' | grep -vF '"Claude Power Guard"' \
           | sed -E 's/^ *pid ([0-9]+)\(([^)]*)\).*/\1:\2/' | sort -u | tr '\n' ' ' | sed 's/ $//')
  asleep=$(python3 -I -c 'import ctypes, ctypes.util
cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
cg.CGMainDisplayID.restype = ctypes.c_uint32; cg.CGDisplayIsAsleep.argtypes = [ctypes.c_uint32]
print("true" if cg.CGDisplayIsAsleep(cg.CGMainDisplayID()) else "false")' 2>/dev/null)
  lid=false
  ioreg -r -k AppleClamshellState -d 1 | grep -q '"AppleClamshellState" = Yes' && lid=true
  power=Battery
  pmset -g ps | head -1 | grep -q "AC Power" && power=AC
  sleeps=$(pmset -g stats | awk -F: '/^Sleep Count/ {print $2+0; exit}')
  workloads=$("$PG" status --json 2>/dev/null | python3 -I -c 'import sys, json
try: print(" ".join("%s:%s" % (w["kind"], w["ref"]) for w in json.load(sys.stdin)["state"]["workloads"]))
except Exception: print("?")' 2>/dev/null)
  printf '{"t":%s,"hid_idle_s":%s,"locked":%s,"saver":%s,"display_assertions":%s,"system_assertions":%s,"guard_display":%s,"guard_system":%s,"other_display_owners":"%s","display_asleep":%s,"lid_closed":%s,"power":"%s","sleep_count":%s,"workloads":"%s"}\n' \
    "$now" "${idle:-null}" "$locked" "$saver" "${disp:-null}" "${sys:-null}" "$gd" "$gs" "$others" \
    "${asleep:-null}" "$lid" "$power" "${sleeps:-null}" "$workloads" >> "$OUT"
  sleep "$INTERVAL"
done
