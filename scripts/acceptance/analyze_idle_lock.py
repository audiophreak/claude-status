#!/usr/bin/env python3
"""Summarize an idle_lock_monitor.sh JSONL run for the Power Guard screen-lock test.

usage: python3 scripts/acceptance/analyze_idle_lock.py RUN.jsonl [INTERVAL_SECONDS]

Splits the run into phases by whether the Power Guard held the display assertion, and for each
phase reports the longest stretch without keyboard/mouse input, whether the display slept, the
screen saver ran or the screen locked, other display-assertion owners, and any system sleep.
A phase proves lock prevention only if it had an input-free stretch longer than the screen-saver
delay (and the display-sleep delay) with no other display assertion and the Mac awake.
"""
import json, subprocess, sys, time

rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
interval = int(sys.argv[2]) if len(sys.argv) > 2 else 30
if not rows:
    sys.exit("no samples")

def hm(t): return time.strftime("%H:%M:%S", time.localtime(t))

def setting(cmd, key):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=10).stdout
        for line in out.splitlines():
            parts = line.split()
            if parts and parts[0] == key:
                return int(parts[1])
    except Exception:
        pass
    return None

saver_delay = None
try:
    saver_delay = int(subprocess.run(["defaults", "-currentHost", "read", "com.apple.screensaver", "idleTime"],
                                     capture_output=True, text=True, timeout=10).stdout.strip())
except Exception:
    pass
display_delay = setting(["pmset", "-g"], "displaysleep")
print("samples %d, %s – %s; screen-saver delay %s s, display-sleep delay %s min" % (
    len(rows), hm(rows[0]["t"]), hm(rows[-1]["t"]), saver_delay, display_delay))

phases, cur = [], None
for r in rows:
    held = bool(r.get("guard_display"))
    if cur is None or cur["held"] != held:
        cur = {"held": held, "rows": []}
        phases.append(cur)
    cur["rows"].append(r)

for p in phases:
    rs = p["rows"]
    gaps = [b["t"] - a["t"] for a, b in zip(rs, rs[1:]) if b["t"] - a["t"] > 3 * interval]
    sleeps = [r.get("sleep_count") for r in rs if r.get("sleep_count") is not None]
    slept = (max(sleeps) - min(sleeps)) if sleeps else None
    first = lambda key: next((hm(r["t"]) for r in rs if r.get(key) is True), None)
    others = sorted({r.get("other_display_owners") for r in rs if r.get("other_display_owners")})
    loads = sorted({r.get("workloads") for r in rs if r.get("workloads")})
    print("\n%s  %s – %s (%d samples)" % ("HELD by Power Guard" if p["held"] else "NOT held",
                                         hm(rs[0]["t"]), hm(rs[-1]["t"]), len(rs)))
    print("  longest input-free stretch: %d s" % max(r.get("hid_idle_s") or 0 for r in rs))
    print("  display asleep first: %s · screen saver first: %s · locked first: %s" % (
        first("display_asleep"), first("saver"), first("locked")))
    print("  lid closed: %s · power: %s" % (sorted({r.get("lid_closed") for r in rs}),
                                          sorted({r.get("power") for r in rs})))
    print("  system sleeps during phase: %s · sample gaps > %d s: %s" % (slept, 3 * interval, gaps or "none"))
    print("  other display-assertion owners: %s" % (others or "none"))
    print("  workloads seen: %s" % (loads[:6] or "none"))
