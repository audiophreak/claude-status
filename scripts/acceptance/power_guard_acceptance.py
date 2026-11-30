#!/usr/bin/env python3
"""Live acceptance test of the INSTALLED Power Guard with real Claude Code CLI sessions.

Drives dedicated interactive CLI test sessions in pseudo-terminals (same approach and the same
harmless scripts/acceptance/bgtask.sh as cli_acceptance.py) and checks, for each scenario:
  * the Power Guard's workload for that session (`claude-power-guard status --json`), and
  * the real assertions in `pmset -g assertions`, owned by the installed daemon's PID.
Other Claude sessions on the Mac (for example the Desktop session running this test) may
hold the Power Guard too, so release is checked per session (its workload disappears), and
global release only when nothing else holds.

Safety: permission prompts are never approved; only bgtask.sh is pre-allowed. The grace
period is temporarily set to 20 s and restored afterwards. Uses a few short turns of the
user's Claude plan. Terminal output is not stored.

usage: python3 scripts/acceptance/power_guard_acceptance.py [--only a,b] [--json OUT]
scenarios: single, successive, background, concurrent, subagent, interrupt, kill, desktop
"""
import argparse, json, os, pty, re, select, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
BGTASK = os.path.join(HERE, "bgtask.sh")
BIN = os.path.expanduser("~/Library/Application Support/ClaudeStatus/bin")
PG = os.path.join(BIN, "claude-power-guard")
CTL = os.path.join(BIN, "claude-status-ctl")

ap = argparse.ArgumentParser()
ap.add_argument("--only", default="")
ap.add_argument("--json", default=os.path.join(os.environ.get("TMPDIR", "/tmp"), "power-guard-acceptance.json"))
a = ap.parse_args()
ONLY = set(x for x in a.only.split(",") if x)
def want(n): return not ONLY or n in ONLY

results, timeline = [], []
T0 = time.time()
def log(m): print("%7.1fs %s" % (time.time() - T0, m), flush=True)
def check(sc, name, cond, detail=""):
    results.append({"scenario": sc, "check": name, "status": "PASS" if cond else "FAIL", "detail": str(detail)})
    log("  %s  [%s] %s%s" % ("PASS" if cond else "FAIL", sc, name, (" — %s" % (detail,)) if detail != "" else ""))

def status():
    try:
        return json.loads(subprocess.run([PG, "status", "--json"], capture_output=True, text=True, timeout=20).stdout)
    except Exception:
        return {}

def pmset_owned():
    """(display, system, display_count) for assertions named exactly 'Claude Power Guard' by the daemon."""
    st = status().get("state", {})
    pid = st.get("daemonPid")
    out = subprocess.run(["pmset", "-g", "assertions"], capture_output=True, text=True).stdout
    lines = [l for l in out.splitlines() if 'named: "Claude Power Guard"' in l]
    mine = [l for l in lines if l.strip().startswith("pid %s(" % pid)]
    d = any("PreventUserIdleDisplaySleep" in l for l in mine)
    s = any("PreventUserIdleSystemSleep" in l for l in mine)
    return d, s, sum(1 for l in lines if "PreventUserIdleDisplaySleep" in l)

def workload(prefix):
    for w in status().get("state", {}).get("workloads", []):
        if w.get("ref") == "session:" + prefix:
            return w
    return None

env = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "SHELL", "LANG", "TMPDIR") if k in os.environ}
env.update({"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color",
            "COLUMNS": "120", "LINES": "40"})

class Session:
    def __init__(self, first="Reply with exactly the word READY and nothing else."):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(REPO)
            os.execvpe("claude", ["claude", "--permission-mode", "default", "--allowedTools", "Bash(%s *)" % BGTASK, "--", first], env)
        self.prefix = None
    def pump(self, t=0.05):
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], max(0, end - time.time()))
            if r:
                try: os.read(self.fd, 65536)
                except OSError: return
    def send(self, s):
        for ch in s: os.write(self.fd, ch.encode()); self.pump(0.01)
    def key(self, b): os.write(self.fd, b); self.pump(0.3)
    def row(self):
        try:
            d = json.loads(subprocess.run([CTL, "list", "--json"], capture_output=True, text=True, timeout=20).stdout)
        except Exception:
            return None
        r = next((s for s in d["sessions"] if s.get("pid") == self.pid and not s.get("unobserved")), None)
        if r: self.prefix = r["id"]
        return r
    def wait(self, pred, timeout, step=0.5):
        end = time.time() + timeout
        r = None
        while time.time() < end:
            self.pump(step)
            r = self.row()
            if r and pred(r): return r
        return r
    def wait_workload(self, pred, timeout):
        end = time.time() + timeout
        w = None
        while time.time() < end:
            self.pump(0.5)
            if self.prefix is None: self.row()
            w = workload(self.prefix) if self.prefix else None
            if pred(w): return True, w
        return False, w
    def prompt(self, text):
        self.pump(0.5); self.send(text); time.sleep(0.4); self.send("\r")
        return time.time()
    def close(self):
        try:
            self.key(b"\x03"); self.pump(1); self.send("/exit"); time.sleep(0.3); self.send("\r")
        except OSError:
            pass
        end = time.time() + 10
        while time.time() < end:
            self.pump(0.1)
            try:
                d, _ = os.waitpid(self.pid, os.WNOHANG)
                if d: return
            except ChildProcessError: return
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try: os.kill(self.pid, sig)
            except ProcessLookupError: return
            time.sleep(2)

def done(r, after): return r["label"] == "Complete" and r["lastEvent"] in ("Stop", "SubagentStop") and time.time() > after + 1

cfg = json.loads(subprocess.run([PG, "config", "show"], capture_output=True, text=True).stdout or "{}")
orig_grace = int(cfg.get("graceSeconds", 120))
subprocess.run([PG, "config", "set", "graceSeconds", "20"], capture_output=True)
log("Power Guard acceptance; daemon pid %s; grace temporarily 20 s (was %d s)" % (status().get("state", {}).get("daemonPid"), orig_grace))

sessions = []
try:
    s = Session(); sessions.append(s)
    r = s.wait(lambda r: r["label"] == "Complete", 120)
    check("single", "CLI session observed", r is not None and r["client"] == "cli", r and r["client"])

    if want("single"):
        t = s.prompt("Run the Bash tool in the FOREGROUND (run_in_background false) with exactly: %s 15   then reply only: ok" % BGTASK)
        ok, w = s.wait_workload(lambda w: w is not None and w["kind"] == "foreground", 60)
        check("single", "turn running -> foreground workload (client cli, level full)", ok and w["client"] == "cli" and w["level"] == "full", w)
        d, sy, n = pmset_owned()
        check("single", "pmset: PreventUserIdleDisplaySleep + PreventUserIdleSystemSleep owned by the daemon", d and sy, (d, sy))
        check("single", "pmset: exactly one Power Guard display assertion", n == 1, n)
        r = s.wait(lambda r: done(r, t), 120)
        ok, w = s.wait_workload(lambda w: w is None, 30)
        check("single", "Stop (no background) -> workload removed", ok, w)

    if want("successive"):
        t1 = s.prompt("Reply only: one")
        ok1, _ = s.wait_workload(lambda w: w is not None, 30)
        s.wait(lambda r: done(r, t1), 90)
        t2 = s.prompt("Reply only: two")
        ok2, _ = s.wait_workload(lambda w: w is not None, 30)
        s.wait(lambda r: done(r, t2), 90)
        check("successive", "each successive turn registers as a workload", ok1 and ok2, (ok1, ok2))
        st = status().get("state", {})
        check("successive", "grace period covers the gap between turns (still held right after)", st.get("intendedLevel") == "full", st.get("intendedLevel"))

    if want("background"):
        t = s.prompt("Background test: start a Bash tool call with run_in_background true running exactly: %s 45   "
                     "then end your turn immediately replying only: started. When notified it finished, reply only: ok (no tools)." % BGTASK)
        r = s.wait(lambda r: r["label"] == "Working — Background", 90)
        ok, w = s.wait_workload(lambda w: w is not None and w["kind"] == "background", 30)
        check("background", "foreground finished, background shell running -> background workload", ok, w)
        time.sleep(25)   # beyond the 20 s grace period
        ok, w = s.wait_workload(lambda w: w is not None and w["kind"] == "background", 5)
        d, sy, _ = pmset_owned()
        check("background", "still held after the grace period while the task runs (pmset)", ok and d and sy, (w, d, sy))
        r = s.wait(lambda r: done(r, t + 40), 150)
        ok, w = s.wait_workload(lambda w: w is None, 30)
        check("background", "task finished, Claude continued and stopped -> workload removed", ok and r is not None, (r and r["label"], w))

    if want("subagent"):
        t = s.prompt("Subagent test: use the Agent tool with run_in_background true and subagent_type general-purpose, with the prompt "
                     "'Run the Bash tool in the foreground with exactly: %s 30   then reply only: sub-done.' "
                     "End your own turn immediately replying only: launched. When it reports back, reply only: received (no tools)." % BGTASK)
        r = s.wait(lambda r: r["label"] == "Working — Background", 120)
        ok, w = s.wait_workload(lambda w: w is not None and w["kind"] in ("background", "subagent"), 30)
        check("subagent", "parent finished, background subagent running -> held", ok, w)
        r = s.wait(lambda r: done(r, t + 20), 180)
        ok, w = s.wait_workload(lambda w: w is None, 60)
        check("subagent", "subagent reported, parent finished -> workload removed", ok, w)

    if want("concurrent") or want("kill"):
        s2 = Session("Concurrency test: run the Bash tool in the FOREGROUND with exactly: %s 25   then reply only: two." % BGTASK)
        sessions.append(s2)
        t = s.prompt("Run the Bash tool in the FOREGROUND with exactly: %s 20   then reply only: one." % BGTASK)
        ok1, w1 = s.wait_workload(lambda w: w is not None, 60)
        ok2, w2 = s2.wait_workload(lambda w: w is not None, 60)
        both = workload(s.prefix) is not None and workload(s2.prefix) is not None
        check("concurrent", "two concurrent CLI sessions -> two independent workloads", ok1 and ok2 and both and s.prefix != s2.prefix,
              (s.prefix, s2.prefix))
        st = status().get("state", {})
        check("concurrent", "status counts both sessions", st.get("activeSessions", 0) >= 2, st.get("activeSessions"))
        _, _, n = pmset_owned()
        check("concurrent", "still one Power Guard display assertion (single owner)", n == 1, n)
        s.wait(lambda r: done(r, t), 120)
        ok, _ = s.wait_workload(lambda w: w is None, 30)
        still = workload(s2.prefix) is not None or (s2.row() or {}).get("label") == "Complete"
        check("concurrent", "first session finishing does not affect the second", ok and still)
        s2.wait(lambda r: r["label"] == "Complete", 120)

        if want("kill"):
            s2.prompt("Write a 600-word story about a lighthouse keeper. Do not use any tools.")
            okw, _ = s2.wait_workload(lambda w: w is not None, 30)
            os.kill(s2.pid, signal.SIGKILL)
            t0 = time.time()
            reap_by = t0 + 15   # never block: macOS can leave a killed process exiting for a long time
            while time.time() < reap_by:
                try:
                    if os.waitpid(s2.pid, os.WNOHANG)[0]: break
                except ChildProcessError: break
                time.sleep(0.2)
            ok, w = s2.wait_workload(lambda w: w is None, 30)
            check("kill", "Claude process killed mid-turn -> workload removed (PID + start time liveness)", okw and ok,
                  "%.1fs" % (time.time() - t0))
            sessions.remove(s2)

    if want("interrupt"):
        t = s.prompt("Interrupt test: run the Bash tool in the FOREGROUND (run_in_background false) with exactly: %s 90" % BGTASK)
        ok, _ = s.wait_workload(lambda w: w is not None, 60)
        time.sleep(5)
        s.key(b"\x1b")
        t0 = time.time()
        ok2, w = s.wait_workload(lambda w: w is None, 180)
        check("interrupt", "Esc during a tool: hold ends without a Stop event (interrupt / idle_prompt)", ok and ok2,
              "workload ended %.0fs after Esc" % (time.time() - t0))
        s.key(b"\x03")

    if want("desktop"):
        st = status().get("state", {})
        desk = [w for w in st.get("workloads", []) if w.get("client") == "desktop"]
        check("desktop", "Desktop Code-tab session workloads visible alongside CLI ones", len(desk) > 0,
              [(w["kind"], w["ref"]) for w in desk])
finally:
    for x in sessions: x.close()
    subprocess.run([PG, "config", "set", "graceSeconds", str(orig_grace)], capture_output=True)
    log("grace period restored to %d s" % orig_grace)

json.dump({"results": results}, open(a.json, "w"), indent=1)
p = sum(1 for x in results if x["status"] == "PASS"); f = sum(1 for x in results if x["status"] == "FAIL")
log("Power Guard acceptance: %d passed, %d failed (details: %s)" % (p, f, a.json))
sys.exit(0 if f == 0 else 1)
