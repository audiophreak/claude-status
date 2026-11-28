#!/usr/bin/env python3
"""Production-window acceptance test for the dashboard layout.

Starts an ISOLATED instance of a built Claude Status bundle (temporary CLAUDE_STATUS_HOME and
CLAUDE_CONFIG_DIR; the real state, settings and installed app are not touched). Its menu bar item
reads "TEST". SwiftUI has no API to present a MenuBarExtra and the status item is hosted by the
system, so a PERSON OPENS THE PANEL WITH ONE CLICK on that item; the script waits for it. Then,
with the panel left open, it feeds synthetic hook events through the bundle's real hook helper
and measures the real panel window through the in-app UI probe (Sources/ClaudeStatusApp/UIProbe.swift)
after every change: 0, 1, 2, 6, 10, 20 and 24 sessions added while the panel stays open,
variable-height rows (background tasks, scheduled continuation, error, permission, long project
name, worktree), a monitoring-health warning, a limited usable screen height, light and dark
appearance, and removals while open. PNGs of the panel window are written to --out.

Keep the pointer away from the panel while the test runs (about a minute); clicking elsewhere
closes it. No Claude session, prompt or permission dialog is touched; no unrelated process is
signalled.

usage: scripts/acceptance/dashboard_layout.py [--bundle PATH.app] [--out DIR] [--report-only]
  --report-only  record measurements without asserting the adaptive-layout criteria (used to
                 document the behaviour of an older build)
exit status: 0 when every check passed (or --report-only), 1 otherwise
"""
import argparse
import datetime
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ap = argparse.ArgumentParser()
ap.add_argument("--bundle", default=os.path.join(ROOT, ".build/dist/Claude Status.app"))
ap.add_argument("--out", default=None)
ap.add_argument("--report-only", action="store_true")
ap.add_argument("--close-probe", action="store_true",
                help="instead of the layout sequence: stress the menu bar label width with the panel open, "
                     "then bring the Finder to the front once, and record what closes the panel")
ap.add_argument("--wait-open", type=float, default=1800, help="seconds to wait for the click (default 1800)")
args = ap.parse_args()

APP = os.path.join(args.bundle, "Contents/MacOS/ClaudeStatus")
HOOK = os.path.join(args.bundle, "Contents/Helpers/claude-status-hook")
CTL = os.path.join(args.bundle, "Contents/Helpers/claude-status-ctl")
for p in (APP, HOOK, CTL):
    if not os.access(p, os.X_OK):
        sys.exit("missing executable: " + p)

tmp_root = os.environ.get("TMPDIR", "/tmp").rstrip("/")
W = tempfile.mkdtemp(prefix="claude-status-layout.", dir=tmp_root)
H = os.path.join(W, "home")
CFG = os.path.join(W, "claude-config")
PROBE = os.path.join(H, "probe")
DUMP = os.path.join(H, "dump.json")
PROJECTS = os.path.join(W, "projects")
OUT = args.out or os.path.join(W, "out")
for d in (H, CFG, PROBE, PROJECTS, OUT):
    os.makedirs(d, exist_ok=True)
with open(os.path.join(CFG, "settings.json"), "w") as f:
    f.write("{}\n")
ENV = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "CLAUDE_STATUS_HOME": H, "CLAUDE_CONFIG_DIR": CFG}
SETTINGS = os.path.join(CFG, "settings.json")

results = {"bundle": os.path.basename(args.bundle), "steps": [], "checks": []}
failures = 0
app = None
seq = 0


def action(kind, detail):
    """Driver actions with timestamps, to line them up with the app's window-event log."""
    results.setdefault("actions", []).append({"t": time.time(), "kind": kind, "detail": detail})


def ctl(*a):
    action("ctl", a[0] if a else "")
    return subprocess.run([CTL, *a], env=ENV, capture_output=True, text=True)


def hook(payload):
    action("hook", "%s %s" % (payload.get("hook_event_name"), payload.get("session_id")))
    subprocess.run([HOOK], input=json.dumps(payload).encode(), env=ENV, check=False)


# Events that dismiss a MenuBarExtra window by design (a click outside it, Escape, a Space change,
# display sleep, screen lock). A close with none of these just before it is a defect.
DISMISSALS = ("globalMouseDown", "localMouseDown", "localEscape", "NSWorkspaceActiveSpaceDidChangeNotification",
              "NSWorkspaceScreensDidSleepNotification", "NSWorkspaceSessionDidResignActiveNotification", "screenIsLocked")


def close_cause(events):
    """For the first panelHidden in `events`: the interaction recorded up to 1 s before it, or None
    if the panel closed without one. Returns (hidden?, cause)."""
    hidden = [e for e in events if e["event"] == "panelHidden"]
    if not hidden:
        return False, None
    t = hidden[0]["t"]
    before = [e for e in events if e["event"] in DISMISSALS and t - 1.0 <= e["t"] <= t]
    return True, (before[-1]["event"] + (" (menu bar)" if before[-1].get("inMenuBar") else "")) if before else None


def print_timeline(events, until):
    """Window events and driver actions of the few seconds before the panel was found closed."""
    since = until - 12
    rows = [(e["t"], "app   " + e["event"] + " " + " ".join("%s=%s" % (k, e[k]) for k in
                                                         ("class", "visible", "key", "occluded", "from", "to", "bundle", "appActive", "inMenuBar", "window")
                                                         if k in e)) for e in events if e.get("t", 0) >= since]
    rows += [(a["t"], "drive " + a["kind"] + " " + a["detail"]) for a in results.get("actions", []) if since <= a["t"] <= until]
    for t, text in sorted(rows):
        print("    %+7.3f %s" % (t - until, text))


def check(name, ok, detail=""):
    global failures
    results["checks"].append({"name": name, "ok": bool(ok), "detail": detail})
    if not ok and not args.report_only:
        failures += 1
    print(("PASS " if ok else ("NOTE " if args.report_only else "FAIL ")) + name + (" — " + detail if detail else ""))


def probe(act, **kw):
    global seq
    seq += 1
    name = "request-%04d" % seq
    req = dict(action=act, **kw)
    tmp = os.path.join(PROBE, "." + name)
    with open(tmp, "w") as f:
        json.dump(req, f)
    os.rename(tmp, os.path.join(PROBE, name + ".json"))
    res = os.path.join(PROBE, name + ".result.json")
    deadline = time.time() + 10
    while time.time() < deadline:
        if os.path.exists(res):
            time.sleep(0.02)
            with open(res) as f:
                return json.load(f)
        time.sleep(0.05)
    raise RuntimeError("probe did not answer " + act)


def dump():
    try:
        with open(DUMP) as f:
            return json.load(f)
    except Exception:
        return None


def visible_count():
    d = dump()
    return None if d is None else sum(1 for s in d["sessions"] if not s["dismissed"])


def wait_visible(n, timeout=8):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if visible_count() == n:
            return True
        time.sleep(0.05)
    return False


def wait_stable(timeout=8):
    """Removals: Clear Finished hides ended sessions and also completed ones whose process still
    runs (by design), so the visible count is read from the state dump once it stops changing."""
    deadline = time.time() + timeout
    last, since = visible_count(), time.time()
    while time.time() < deadline:
        time.sleep(0.1)
        n = visible_count()
        if n != last:
            last, since = n, time.time()
        elif n is not None and time.time() - since >= 1.0:
            return n
    return last


def project(name, git=True):
    p = os.path.join(PROJECTS, name)
    os.makedirs(os.path.join(p, ".git") if git else p, exist_ok=True)
    return p


NAMES = ["acme-web", "payments-api", "mobile-backend", "docs-site", "data-pipeline", "ios-app", "release-notes",
         "search-service", "billing-worker", "design-system", "analytics", "auth-gateway", "infra-tools",
         "marketing-site", "edge-cache", "notifications", "reporting", "media-encoder", "feature-flags", "ledger",
         "inventory", "support-portal", "recommendations", "crm-sync"]
KINDS = ["working", "complete", "background", "waiting", "error", "scheduled", "longname", "working-tools",
         "complete", "background-many", "working", "complete"]


def add_session(i):
    sid = "layout-%02d" % i
    kind = KINDS[i % len(KINDS)]
    name = NAMES[i % len(NAMES)]
    if kind == "longname":
        name = "a-very-long-project-name-for-dashboard-layout-testing-" + str(i)
    cwd = project(name)
    base = {"session_id": sid, "cwd": cwd}

    def ev(event, **kw):
        hook(dict(base, hook_event_name=event, **kw))

    ev("SessionStart", source="startup")
    ev("UserPromptSubmit")
    if kind in ("working", "longname"):
        ev("PreToolUse", tool_name="Bash", tool_use_id=sid + "-t1")
    elif kind == "working-tools":
        ev("PreToolUse", tool_name="Read", tool_use_id=sid + "-t1")
        ev("SubagentStart", agent_id=sid + "-a1", agent_type="general-purpose")
    elif kind == "complete":
        ev("Stop", background_tasks=[], session_crons=[])
    elif kind == "background":
        ev("Stop", background_tasks=[{"id": "b1", "type": "shell", "status": "running"},
                                     {"id": "b2", "type": "subagent", "status": "running"}], session_crons=[])
    elif kind == "background-many":
        ev("Stop", background_tasks=[{"id": "b%d" % k, "type": t, "status": "running"}
                                     for k, t in enumerate(["shell", "shell", "subagent", "monitor", "monitor", "subagent"])],
           session_crons=[])
    elif kind == "waiting":
        ev("PreToolUse", tool_name="Bash", tool_use_id=sid + "-t1")
        ev("PermissionRequest", tool_name="Bash", tool_use_id=sid + "-t1")
    elif kind == "error":
        ev("StopFailure", error="rate_limit")
    elif kind == "scheduled":
        due = datetime.datetime.now() + datetime.timedelta(minutes=12)
        ev("Stop", background_tasks=[], session_crons=[{"id": "c1", "recurring": False,
                                                        "schedule": "%d %d %d %d *" % (due.minute, due.hour, due.day, due.month)}])
    return sid


def end_session(sid):
    hook({"session_id": sid, "hook_event_name": "SessionEnd", "reason": "other"})


def wait_panel(label):
    """The panel should stay open. If a measurement finds it closed, look again for a few
    seconds (it may be repositioning); if it stays closed, ask for another click and record it."""
    events = []
    deadline = time.time() + 6
    m = probe("measure")
    events += m.get("windowEvents", [])
    while not m.get("panelOpen") and time.time() < deadline:
        time.sleep(0.25)
        m = probe("measure")
        events += m.get("windowEvents", [])
    if m.get("panelOpen"):
        return False, events
    _, cause = close_cause(events)
    print("  panel closed during %s (%s) — click the TEST menu bar item again to continue"
          % (label, ("dismissed: " + cause) if cause else "NO INTERACTION RECORDED"), flush=True)
    print_timeline(events, time.time())
    closed = m
    closed["closeCause"] = cause
    deadline = time.time() + args.wait_open
    while not m.get("panelOpen") and time.time() < deadline:
        time.sleep(0.5)
        m = probe("measure")
        events += m.get("windowEvents", [])
    if not m.get("panelOpen"):
        raise SystemExit("panel was not reopened")
    time.sleep(1.0)
    closed["windowEvents"] = events
    return closed, events


def step(label, expect_visible, capture=False):
    """expect_visible: the number of sessions the dashboard should list, or None to take the
    settled count from the state dump (removals)."""
    if expect_visible is None:
        expect_visible = wait_stable()
        ok = expect_visible is not None
    else:
        ok = wait_visible(expect_visible)
    time.sleep(0.7)  # let SwiftUI lay out and the panel resize
    closed, events = wait_panel(label)
    m = probe("capture", name=label) if capture else probe("measure")
    m["windowEvents"] = events + m.get("windowEvents", [])
    if closed:
        m["closedBeforeMeasurement"] = closed
    m["label"] = label
    m["visibleSessions"] = expect_visible
    m["stateReached"] = ok
    results["steps"].append(m)
    lists = [s for s in m.get("scrollViews", []) if s["documentHeight"] > 0]
    sv = ", ".join("list %.0f of %.0f pt%s" % (s["visibleHeight"], s["documentHeight"],
                                               " (scrolls)" if s["needsScrolling"] else "") for s in lists) or "no scroll view"
    pf = m.get("panelFrame", {})
    lay = m.get("layout", {})
    natural = lay.get("chrome", 0) + lay.get("list", 0)
    print("  %-34s %2d listed · panel %4.0f pt high (dashboard %4.0f) · %s%s" % (label, expect_visible or 0, pf.get("height", 0), natural, sv,
                                                                  " · REOPENED" if m.get("closedBeforeMeasurement") else ""))
    return m


def ph(m):
    return (m.get("panelFrame") or {}).get("height", float("nan"))


def panel_inside_screen(m):
    pf, vf = m.get("panelFrame"), m.get("panelScreenVisibleFrame")
    if not pf or not vf:
        return False
    return pf["y"] >= vf["y"] - 0.5 and pf["y"] + pf["height"] <= vf["y"] + vf["height"] + 30


def assert_adaptive(m, expect_scroll=None):
    label = m["label"]
    check(label + ": state reached", m["stateReached"])
    check(label + ": panel open", m.get("panelOpen"))
    lay = m.get("layout", {})
    natural = lay.get("chrome", 0) + lay.get("list", 0)
    check(label + ": panel height is the dashboard's natural height (no blank space, nothing cut off)",
          abs(ph(m) - natural) <= 2, "panel %.0f pt, dashboard %.0f pt" % (ph(m), natural))
    scrolling = [s for s in m.get("scrollViews", []) if s["needsScrolling"]]
    if m["visibleSessions"] > 0 and lay:
        content, listh, cap = lay.get("content", 0), lay.get("list", 0), lay.get("cap", 0)
        fits = content <= cap + 0.5
        if expect_scroll is not None:
            check(label + ": %s" % ("scrolls (content exceeds usable height)" if expect_scroll else "fits without scrolling"),
                  (not fits) == expect_scroll, "content %.0f pt, cap %.0f pt" % (content, cap))
        if fits:
            check(label + ": no scroll view needs scrolling", not scrolling,
                  "; ".join("%.0f/%.0f" % (s["visibleHeight"], s["documentHeight"]) for s in scrolling))
            check(label + ": every row fully shown (list height = content height)", abs(listh - content) <= 1,
                  "list %.0f, content %.0f" % (listh, content))
        else:
            check(label + ": exactly one scrolling list", len(scrolling) == 1)
            check(label + ": list fills the usable height", abs(listh - cap) <= 1, "list %.0f, cap %.0f" % (listh, cap))
    check(label + ": panel fits on its screen (header and footer visible)", panel_inside_screen(m),
          json.dumps({"panel": m.get("panelFrame"), "visible": m.get("panelScreenVisibleFrame")}))


def close_probe():
    """Panel-close investigation (docs/ARCHITECTURE.md, "Menu bar panel closing").
    Phase 1 changes the menu bar label's width about 40 times while the panel is open (three
    cycles of counts 1-12, then the count removed); each change makes the system relay out the
    status item. Phase 2 brings another application to the front once without a click (on
    macOS 27.2 the panel stays open). Phase 3 waits for one click outside the panel, the
    ordinary dismissal, so its event signature can be compared with any close in phase 1."""
    probe("measure")  # clear the event log
    churn, closes = [], []
    for cycle in range(3):
        sids = []
        for k in range(12):
            sid = "churn-%d-%02d" % (cycle, k)
            sids.append(sid)
            hook({"session_id": sid, "cwd": project("churn-%02d" % k), "hook_event_name": "SessionStart", "source": "startup"})
            hook({"session_id": sid, "cwd": project("churn-%02d" % k), "hook_event_name": "UserPromptSubmit"})
            time.sleep(0.35)
            m = probe("measure")
            churn.append({"t": time.time(), "working": k + 1, "panelOpen": m.get("panelOpen"),
                          "statusItem": m.get("statusItem"), "windowEvents": m.get("windowEvents", [])})
            if not m.get("panelOpen"):
                churn_closed(churn[-1], closes, "label change to %d" % (k + 1), churn[-2] if len(churn) > 1 else None)
        for sid in sids:
            end_session(sid)
        ctl("clear-finished")
        time.sleep(0.8)
        m = probe("measure")
        churn.append({"t": time.time(), "working": 0, "panelOpen": m.get("panelOpen"),
                      "statusItem": m.get("statusItem"), "windowEvents": m.get("windowEvents", [])})
        if not m.get("panelOpen"):
            churn_closed(churn[-1], closes, "the count was removed", churn[-2] if len(churn) > 1 else None)
    labels = sum(1 for c in churn for e in c["windowEvents"] if e["event"] == "labelText")
    relayouts = sum(1 for c in churn for e in c["windowEvents"]
                    if e.get("class") == "NSStatusBarWindow" and e["event"] in ("NSWindowDidResizeNotification", "NSWindowDidMoveNotification"))
    widths = sorted({round(c["statusItem"]["width"], 1) for c in churn if c.get("statusItem")})
    unexplained = [c for c in closes if not c["closeCause"]]
    results["closeProbe"] = {"labelChurn": churn, "labelChanges": labels, "statusItemRelayouts": relayouts,
                             "statusItemWidths": widths, "closesDuringChurn": len(closes),
                             "closeCauses": [c["closeCause"] for c in closes]}
    check("label churn: %d label changes, %d status item relayouts (widths %s pt), no close without an interaction"
          % (labels, relayouts, widths), not unexplained,
          "%d closes, %d dismissed by an interaction" % (len(closes), len(closes) - len(unexplained)))

    # Phase 2: another application comes to the front (no click). Observation, not a requirement:
    # on macOS 27.2 the panel resigned key but stayed open.
    print("phase 2: bringing the Finder to the front (no click)", flush=True)
    probe("measure")
    r = probe("activateFinder")
    time.sleep(3.0)
    m = probe("measure")
    results["closeProbe"]["finderActivation"] = {"ok": r.get("ok"), "panelOpenAfter": m.get("panelOpen"),
                                                 "windowEvents": m.get("windowEvents", [])}
    print_timeline(m.get("windowEvents", []), time.time())
    print("INFO another app activated: panel %s" % ("stayed open" if m.get("panelOpen") else "closed"), flush=True)
    if not m.get("panelOpen"):
        print("  click the TEST item again to continue", flush=True)
        wait_reopen()

    # Phase 3: the person clicks once outside the panel, the ordinary way it is dismissed.
    print("phase 3: click once on the desktop (outside the panel) ...", flush=True)
    events = []
    deadline = time.time() + args.wait_open
    m = probe("measure")
    while m.get("panelOpen") and time.time() < deadline:
        time.sleep(0.25)
        m = probe("measure")
        events += m.get("windowEvents", [])
    time.sleep(0.5)
    events += probe("measure").get("windowEvents", [])
    results["closeProbe"]["outsideClick"] = {"panelOpenAfter": m.get("panelOpen"), "windowEvents": events}
    print_timeline(events, time.time())
    hidden = [e for e in events if e["event"] == "panelHidden"]
    downs = [e for e in events if e["event"] == "globalMouseDown"]
    check("a click outside the panel closes it, and the probe records the click before the panel hides",
          hidden and downs and downs[0]["t"] <= hidden[0]["t"],
          "mouse-down %+.3f s before hide" % (hidden[0]["t"] - downs[0]["t"]) if hidden and downs else "")


def churn_closed(entry, closes, what, previous=None):
    _, cause = close_cause((previous or {}).get("windowEvents", []) + entry["windowEvents"])
    entry["closeCause"] = cause
    closes.append(entry)
    print("  panel closed after %s (%s) — click the TEST item again"
          % (what, ("dismissed: " + cause) if cause else "NO INTERACTION RECORDED"), flush=True)
    print_timeline(entry["windowEvents"], time.time())
    wait_reopen()


def wait_reopen():
    deadline = time.time() + args.wait_open
    m = probe("measure")
    while not m.get("panelOpen") and time.time() < deadline:
        time.sleep(0.5)
        m = probe("measure")
    if not m.get("panelOpen"):
        raise SystemExit("panel was not reopened")
    time.sleep(1.0)
    probe("measure")


try:
    r = ctl("install-helpers", "--from", os.path.join(args.bundle, "Contents/Helpers"))
    check("helpers installed in the isolated home", r.returncode == 0, r.stderr.strip())
    r = ctl("install-hooks", "--settings", SETTINGS)
    check("fixture hooks installed (isolated settings)", r.returncode == 0, r.stderr.strip())
    app = subprocess.Popen([APP], env=dict(ENV, CLAUDE_STATUS_UI_PROBE=PROBE, CLAUDE_STATUS_STATE_DUMP=DUMP),
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.time() + 15
    while not os.path.exists(os.path.join(PROBE, "ready.json")) and time.time() < deadline:
        time.sleep(0.1)
    check("isolated instance started with the UI probe", os.path.exists(os.path.join(PROBE, "ready.json")))
    time.sleep(1.0)
    probe("appearance", value="light")
    print("waiting for a click on the TEST menu bar item (up to %d s) ..." % args.wait_open, flush=True)
    deadline = time.time() + args.wait_open
    m = probe("measure")
    while not m.get("panelOpen") and time.time() < deadline:
        time.sleep(0.5)
        m = probe("measure")
    time.sleep(1.0)
    results["screens"] = m.get("screens")
    results["statusItemScreenIndex"] = m.get("statusItemScreenIndex")
    check("menu bar panel opened by a click on the TEST item", m.get("panelOpen"), m.get("panelClass", ""))
    if not m.get("panelOpen"):
        raise SystemExit("panel was not opened")
    print("  displays: %d · status item on display %s · panel class %s" % (
        len(m.get("screens", [])), m.get("statusItemScreenIndex"), m.get("panelClass")))

    if args.close_probe:
        close_probe()
        raise SystemExit(0)

    sessions = []
    steps = {}
    steps[0] = step("open-00-sessions", 0, capture=True)
    for target in (1, 2, 6, 10, 20, 24):
        while len(sessions) < target:
            sessions.append(add_session(len(sessions)))
        steps[target] = step("open-%02d-sessions" % target, target, capture=target in (1, 2, 6, 10, 24))

    # Removals while open: end sessions, then Clear Finished (real code path). It hides the ended
    # sessions and, by design, completed ones too, so fewer rows than `target` may remain.
    for target in (10, 6, 2, 0):
        while len(sessions) > target:
            end_session(sessions.pop())
        ctl("clear-finished")
        steps["r%d" % target] = step("removed-to-%02d-sessions" % target, None if target else 0,
                                     capture=target in (6, 2))

    # Six sessions again; dark appearance; a monitoring-health warning; a limited usable height.
    while len(sessions) < 6:
        sessions.append(add_session(len(sessions)))
    steps["six-again"] = step("six-sessions-light", 6, capture=True)
    probe("appearance", value="dark")
    steps["six-dark"] = step("six-sessions-dark", 6, capture=True)
    probe("appearance", value="light")
    ctl("uninstall-hooks", "--settings", SETTINGS)
    probe("refreshHealth")
    steps["warning"] = step("six-sessions-health-warning", 6, capture=True)
    ctl("install-hooks", "--settings", SETTINGS)
    probe("refreshHealth")
    while len(sessions) < 10:
        sessions.append(add_session(len(sessions)))
    probe("screenHeight", value=520.0)
    steps["limited"] = step("ten-sessions-520pt-screen", 10, capture=True)
    probe("screenHeight", value=None)
    steps["unlimited"] = step("ten-sessions-full-screen", 10)
    reopened = [st for st in results["steps"] if st.get("closedBeforeMeasurement")]
    dismissed = ["%s (%s)" % (st["label"], st["closedBeforeMeasurement"]["closeCause"]) for st in reopened
                 if st["closedBeforeMeasurement"].get("closeCause")]
    if dismissed:
        print("NOTE panel dismissed by an interaction (not a defect): " + ", ".join(dismissed))
    check("panel never closed without a click, Escape, Space change or screen lock",
          all(st["closedBeforeMeasurement"].get("closeCause") for st in reopened),
          ", ".join(st["label"] for st in reopened if not st["closedBeforeMeasurement"].get("closeCause")))

    if not args.report_only:
        # From one session on: the empty state shows a two-line message, taller than one row.
        heights = [ph(steps[n]) for n in (1, 2, 6, 10)]
        check("panel grows as sessions are added (1→2→6→10)", all(b > a for a, b in zip(heights, heights[1:])),
              " → ".join("%.0f" % h for h in heights))
        # Row-for-row equality with freshly built panels is covered by --layout-check; here the
        # remaining rows differ (Clear Finished also hides completed sessions).
        down = [ph(steps[24])] + [ph(steps["r%d" % n]) for n in (10, 6, 2)]
        check("panel shrinks as sessions are removed while open (24→10→6→2)", all(b < a for a, b in zip(down, down[1:])),
              " → ".join("%.0f" % h for h in down))
        for n in (10, 6, 2):
            st = steps["r%d" % n]
            check("removed-to-%02d: dashboard lists %s sessions, panel at its natural height" % (n, st["visibleSessions"]),
                  st["visibleSessions"] <= n and abs(ph(st) - st["layout"].get("chrome", 0) - st["layout"].get("list", 0)) <= 2)
        check("removal to 0 restores the empty-state height", abs(ph(steps["r0"]) - ph(steps[0])) <= 1,
              "%.0f vs %.0f" % (ph(steps["r0"]), ph(steps[0])))
        for key in (0, 1, 2, 6, 10, "r6", "r2", "six-again", "six-dark", "warning", "unlimited"):
            assert_adaptive(steps[key], expect_scroll=False if key != 0 else None)
        big = steps[24]
        content_fits = big.get("layout", {}).get("content", 0) <= big.get("layout", {}).get("cap", 0)
        assert_adaptive(steps[20], expect_scroll=None)
        assert_adaptive(big, expect_scroll=None)
        check("24 sessions: scrolls only if the content exceeds the usable height", True,
              "content %.0f pt, cap %.0f pt → %s" % (big["layout"].get("content", 0), big["layout"].get("cap", 0),
                                                       "fits" if content_fits else "scrolls"))
        assert_adaptive(steps["limited"], expect_scroll=True)
        check("limited screen: panel no taller than the 520 pt usable height",
              ph(steps["limited"]) <= 520 + 0.5, "%.0f pt" % ph(steps["limited"]))
        check("usable height restored: panel grows back to the full ten-session height",
              abs(ph(steps["unlimited"]) - ph(steps[10])) <= 1, "%.0f vs %.0f" % (ph(steps["unlimited"]), ph(steps[10])))
        check("dark appearance applied", steps["six-dark"].get("appearance") == "NSAppearanceNameDarkAqua")
        check("health warning makes the panel taller than the healthy six-session panel",
              ph(steps["warning"]) > ph(steps["six-again"]), "%.0f vs %.0f" % (ph(steps["warning"]), ph(steps["six-again"])))
        check("light and dark six-session panels have the same height",
              abs(ph(steps["six-dark"]) - ph(steps["six-again"])) <= 1)
        on_status_screen = all(s.get("panelScreenIndex") == results["statusItemScreenIndex"]
                               for s in results["steps"] if s.get("panelOpen"))
        check("panel is sized for the display that shows its menu bar item", on_status_screen)
finally:
    if app is not None:
        app.send_signal(signal.SIGTERM)
        try:
            app.wait(5)
        except subprocess.TimeoutExpired:
            app.kill()
            app.wait(5)
    with open(os.path.join(OUT, "layout-results.json"), "w") as f:
        json.dump(results, f, indent=2, sort_keys=True)
    for name in os.listdir(PROBE):
        if name.endswith(".png") and OUT != PROBE:
            shutil.copy2(os.path.join(PROBE, name), os.path.join(OUT, name))
    if args.out is None:
        print("results kept in " + OUT)
    else:
        if W.startswith(tmp_root + "/claude-status-layout."):
            shutil.rmtree(W)

print("%d checks, %d failed" % (len(results["checks"]), failures))
sys.exit(1 if failures else 0)
