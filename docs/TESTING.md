# Testing

`scripts/test.sh` runs everything automated. No test writes to the real
`~/.claude/settings.json` or the installed state; destructive and negative cases use unique
temporary directories.

## Unit tests (`swift test`, 204 tests)

| Suite | Covers |
|---|---|
| `HookEventParserTests` | Documented field extraction; sensitive fields never retained; malformed / non-object / missing / invalid input rejection; session-ID path traversal; invalid optional fields dropped; unknown events; oversized payload prefix scan |
| `StateMachineTests` | Full turns, multiple turns, permission → waiting → resume, permission denied, AskUserQuestion / ExitPlanMode, elicitation, non-terminal tool failure, interrupt, StopFailure, subagent Stop never completing the parent, background subagents after Stop, Stop-hook continuation, duplicates, out-of-order, clock jumps, missing SessionStart, Unknown until evidence, idle_prompt semantics, SessionEnd / resume, compaction, concurrent sessions, context/worktree identity, bounds |
| `PresentationTests` | Aggregate precedence (exhaustive pairs), counts, ended sessions, long-running tool not stale, silent turn → Unknown (never Complete), sleep not counted, Waiting never stale, process exit, retention never removing active sessions, elapsed / time text, formatting, ordering |
| `StoreAndRunnerTests` | Atomic save/load with 0600/0700 modes, corrupt / renamed / oversized records, temp-file filtering, rejected input writes nothing, 400 concurrent events with no lost updates, lock timeout fails open, bounded stdin drain, client detection, PID-reuse-safe liveness, retention scenario, git repo / worktree detection, worktree sessions stay distinct |
| `HookConfiguratorTests` | Install into missing / empty / unrelated / existing-hooks configs; exact preservation (incl. sleep-prevention hook, number text, key order); schema of the added handler; idempotence (byte-identical); duplicate collapse; moved hook path repair; partial install; selective uninstall restoring original bytes; later changes kept; mixed groups; invalid JSON / structure refused and untouched; concurrent modification detected; dry run; symlinked settings; backup + rollback |
| `BackgroundAndDiscoveryTests` | The v1.0.0 defect step by step (foreground turn → background command → Stop with a running task → **Working — Background** → automatic continuation → Working — Continuing → Stop with none → Complete); continuation via `UserPromptSubmit`; Stop without a report → Unknown; cancelled / failed / unknown task statuses; API error with background work; concurrent Desktop background + CLI foreground; three tasks draining one by one; out-of-order Stop; missing continuation → Unknown after 8 h; process exit with background work; restart forgets old tasks; one-shot vs recurring wakeups; unobserved processes listed as Unknown and counted in the aggregate; discovery → observed on the next event without restart (PID + start time, PID reuse, cwd fallback); Clear Finished hides live sessions and never deletes background work; retention never deletes live sessions; health distinguishes coverage gaps, hook failures, unreported background work and genuine inactivity; parser keeps only id/type/status; 1.0.0 records still decode; Desktop/CLI process classification |
| `HelperInstallerTests`, `ClaudePathsTests` | Helper install modes, idempotence, updates, refusal of missing/symlinked sources; settings path resolution (`CLAUDE_CONFIG_DIR`, `HOME`) |
| `OrderedJSONTests` | Byte-exact round trip of `JSON.stringify` format, escapes and surrogates, invalid input, depth limit, key order and duplicates |
| `RemediationV110Tests` | Permission tracking per tool call and thread (parallel tools, subagent requests, background activity, grant, denial by moving on, Esc denial), AskUserQuestion / plan approval through the permission flow, Desktop stop evidence (internal-agent SubagentStop), `/btw` self-correction, interrupt = cancellation not error, Esc silence bounds, Bash-bounded silence, background report provenance ("reported … ago", "at last report"), background subagent evidence, subagent never completing the parent, cron next-fire times, one-shot wakeup time without the prompt, overdue wakeups, scheduled + background overlap, sleep not counted (kernel wake time), concurrent sessions in one folder, PID reuse, PID-less records, restart reconciliation, storage bound, hidden session reappearing, sanitized diagnostic report (no ids, names, paths, e-mail), internal-agent parsing, rollback compatibility of records |
| `DashboardLayoutTests` | Adaptive dashboard height: 0–10 sessions never scroll and grow with each session; 24 sessions scroll only when they exceed the usable height; the old 380 pt cap is gone; exact switch to scrolling at the boundary; fractional heights never clip a row; health warnings reduce the room for the list; limited heights; additions and removals give the same result; available height from the panel's display |
| `PowerPolicyTests`, `PowerGuardEngineTests`, `PowerControlTests`, `LegacyKeepAwakeTests` | Power Guard: foreground / background-after-Stop / stale background report / missing vs empty `background_tasks` / wakeup levels (soon, later, distant, overdue, recurring) / waiting with and without background / exited, ended, unobserved, stale and interrupted sessions / subagent activity window; grace period, full→system downgrade, clock jumps, concurrent sessions, leases, manual hold, disabled, display prevention off; engine lifecycle with a fake backend, duplicate and out-of-order events, process termination, assertion loss recovery, create failure reported, grace across restart, lease expiry and process exit, manual hold expiry, corrupt config, log without session content; config clamping and parsing, durations, lease ids / labels / modes, report detection of dead daemon, stale state, intended-vs-verified mismatch and uninstalled service; launch agent plist and isolation from the real launchd domain; legacy keep-awake removal preserving other hooks, exact restore, refusal of foreign handlers, own hook never matched, only the exact legacy caffeinate matched |
| `RecordedSequenceTests` | Replays 15 sanitized event sequences recorded live (Desktop and CLI) through the parser and state machine with invariants (never Complete while background work or a wakeup is reported, never Error without `StopFailure`) and the expected labels |

## Integration tests (`scripts/integration-test.sh`, 65 checks)

Run the real signed executables from `.build/dist`:

* **Hook**: exit 0 and silent for valid, empty, garbage, non-object, traversal, missing-field
  and injection-shaped input; prompt text never stored; record/directory modes; 6 MB payload;
  unwritable state root; lock held by another process (bounded < 2 s); corrupt record
  recovery; 60 concurrent hook processes; latency (100 runs).
* **Settings**: install / verify / preserve / idempotent / uninstall-to-original-bytes for
  each fixture in `Tests/Fixtures/settings`; missing file; sleep-prevention hook preserved;
  6 concurrent installers; uninstall keeping later changes and hooks; guarded restore refusal;
  invalid files refused and untouched; a **read-only copy of the real settings file**
  (install is purely additive, preserved, install+uninstall byte-identical); backup modes.
* **Diagnostics**: missing hook executable detected (exit 2) and recovery.
* **App** (isolated instance with its own state root): start-up, retention at launch
  (old finished removed, old waiting kept), Waiting aggregate, approval → Working,
  event-to-indicator latency, 13 concurrent sessions listed, Error-over-Working precedence
  with working count, restart recovery including events received while the app was down,
  missing-hook health, watcher re-arm after the state directory is replaced.

## Installer round trip (`scripts/installer-roundtrip-test.sh`, 29 checks)

Runs the real `install.sh`, a re-install (update) and `uninstall.sh` (with and without
`--purge-backups`) against a temporary fake `HOME` whose settings already contain unrelated hooks.
It checks the bundle signature, helpers, hook health, preservation, file mode, backup bytes,
that a re-install doesn't rewrite settings, byte-identical restoration and state purge. It also
hashes the real user's settings file before and after to prove it was not touched. A second fake
`HOME` exercises the downloaded-app flow: `ClaudeStatus --setup-hooks` / `--remove-hooks` run the
same code as the in-app buttons (helpers copied from the bundle, hooks registered and preserved,
idempotent, removal byte-identical).

## Upgrade and rollback (`scripts/upgrade-rollback-test.sh`, 28 checks)

Downloads the previous public release (checksum-verified), installs it in a fake `HOME` with
its own `--setup-hooks`, records sessions with *its* hook, upgrades with this build's
`install.sh`, rolls back with `scripts/rollback.sh`, and upgrades again. Checks: settings
byte-identical throughout (the registration is the same in 1.x), no duplicate registrations,
unrelated settings preserved, helpers switched in both directions, records readable in both
directions, a background session still *Working — Background* and a mid-turn session still
*Working* after the upgrade, the upgraded hook ingesting new events, the self-test, the old
bundle moved to the Trash, and the real settings file untouched.

## Dashboard layout

* `ClaudeStatus --layout-check` (run by `scripts/test.sh` and CI) hosts the real
  `DashboardView` in offscreen windows with synthetic sessions: 0, 1, 2, 6, 10, 20 and 24
  sessions, every row shape (background tasks, scheduled continuation, permission, error, long
  project and worktree names), additions and removals in the same view, a monitoring-health
  warning, usable heights of 3000, 900, 700, 520 and 300 pt, a window left taller than its
  content (it must shrink back), and light and dark appearance. It checks the layout logic;
  it does not show that the real menu bar panel behaves the same way.
* `python3 scripts/acceptance/dashboard_layout.py [--bundle PATH.app]` tests the **real
  `MenuBarExtra` panel**. It starts an isolated instance of a built bundle (temporary
  `CLAUDE_STATUS_HOME` and `CLAUDE_CONFIG_DIR`; the installed app, real settings and state are
  not touched) whose menu bar item reads "TEST". SwiftUI has no API to open a `MenuBarExtra`
  and on macOS 27 the status item is hosted by the system, so a person opens the panel with
  one click. With the panel open, the script feeds hook events through the bundle's real hook
  helper and measures the panel window after every change through a test-only probe (active
  only inside an isolated `CLAUDE_STATUS_HOME`; no private API, no Accessibility permission).
  It writes `layout-results.json` and PNGs of the panel window. The probe also logs window,
  activation, label and input events (event kinds and times only). Every close is labelled
  with the interaction that dismissed it; only a close without one fails.
  `--close-probe` instead changes the menu bar label width about 40 times with the panel open,
  brings the Finder to the front, then waits for one click outside the panel (see
  ARCHITECTURE.md, "Menu bar panel closing").

## Power Guard integration (`scripts/power-guard-test.sh`, 47 checks)

Runs the real `claude-power-guard daemon` and `claude-status-hook` with an isolated state
root and a distinct assertion name, and checks **real IOKit assertions in `pmset -g
assertions`** (type, name and owning PID): idle → none; prompt → display + system owned by
the daemon; Stop → held during grace, released after; Stop with a running background task →
held past grace until a later Stop reports none; missing `background_tasks` → bounded hold;
two concurrent sessions → one set of assertions; duplicate Stop; Claude process killed
(SIGKILL, no Stop / SessionEnd) → released; a Bash command that ends without any hook event (Esc) → released once its process is gone, held while it runs; `run` and `lease acquire --pid/--ttl` (process
exit, TTL expiry and pruning); manual hold with expiry and release; disable / enable; a
wakeup two hours away → system-only; SessionEnd; daemon SIGKILL → macOS drops the
assertions at once and `verify` fails; restart re-acquires; SIGTERM → released and state
`stopped`; restart within grace keeps holding; an unrelated `caffeinate -di` is untouched
and keeps its assertions; state modes 0700/0600; log without prompts or session ids; hook
still silent.

## Real-world acceptance

* `python3 scripts/acceptance/cli_acceptance.py` drives a dedicated interactive `claude` CLI
  session in a pseudo-terminal through the CLI matrix and checks the labels the installed
  Claude Status derives (`claude-status-ctl list --json`). It never approves a permission.
* `python3 scripts/acceptance/soak.py` is the extended-duration test (31 minutes by default,
  app restart included; see below).
* `python3 scripts/acceptance/power_guard_acceptance.py [--only a,b]` drives dedicated
  interactive `claude` CLI sessions against the installed Power Guard (single, successive,
  background, subagent, concurrent, kill, interrupt, desktop) and checks its workloads and
  `pmset -g assertions`. It lowers the grace period to 20 s for the run and restores it.
* `scripts/acceptance/idle_lock_monitor.sh SECONDS OUT.jsonl` records HID idle time, screen
  lock and screen saver state, display sleep, lid, power source, system sleeps, the assertion
  owners and Power Guard's workloads every 30 s, without generating input.
  `python3 scripts/acceptance/analyze_idle_lock.py OUT.jsonl` splits a run into held and
  released phases.
* Desktop sessions are driven through dedicated, disposable Desktop Code sessions in a
  throwaway folder whose project settings pre-allow only a harmless test script;
  `scripts/acceptance/watch_session.py` records the labels Claude Status derives. A test-only
  probe hook in that folder recorded which events and fields Claude Code emits (names and
  structure only); the sanitized sequences are in `Tests/Fixtures/recorded/`.

## Results — v1.2.0 (2026-11-30, macOS 27.2.1, Apple silicon; Claude Code CLI 2.1.326; Claude Desktop with bundled Claude Code 2.1.330)

### Automated

| Suite | Result |
|---|---|
| Unit tests (`swift test`) | **204 / 204** passed (43 in `PowerGuardTests`) |
| Dashboard layout check | **passed** (the Power Guard section is included in the natural height) |
| Integration / installer round trip / upgrade 1.1.1 → 1.2.0 → rollback | **65 / 65**, **29 / 29**, **28 / 28** |
| Power Guard integration (`scripts/power-guard-test.sh`, real IOKit assertions, isolated) | **47 / 47** |
| Performance (`scripts/perf.sh`) | idle CPU 0.033 %, 18 MB footprint, hook median 5.4 ms, event → indicator 76 ms, start-up 122 ms, bundle 6.8 MB; Power Guard daemon ≈ 10 MB RSS, ≈ 0.1 % CPU |

### Live acceptance (`power_guard_acceptance.py`, installed 1.2.0, real `claude` CLI sessions)

First run: **16 passed, 3 failed**. All three failures were real defects, fixed before release
(see CHANGELOG):

* **subagent**: after the background subagent reported and the parent stopped, the hold stayed
  for the 2-minute subagent activity window. Subagent activity older than the last background
  report no longer counts.
* **concurrent** "first session finishing does not affect the second": a cascade of the
  subagent defect (the first session's workload never ended).
* **interrupt**: Esc during a foreground Bash tool fires **no hook event** in Claude Code 2.1.326,
  so the session stayed "working" for more than 180 s. The guard now checks the session's
  processes: when only Bash tools are in flight, nothing has been reported for
  `interruptedToolSeconds` (30 s) and the Claude process has no child started during the turn,
  the turn is treated as interrupted.

Reruns of the failed and affected scenarios on the fixed build:

* subagent, concurrent: **5 / 5 passed** (subagent workload removed once it reported and the parent stopped;
  two sessions, two workloads, one display assertion; the first finishing left the second held).
* kill, interrupt, desktop (with concurrent again): **8 / 8 passed**. Killed with `SIGKILL`
  mid-turn, the session's workload was gone 15.6 s after the kill; that figure includes up to
  15 s the script spends reaping the process, so it is an upper bound. Esc during a foreground
  Bash tool: the workload ended 29 s after Esc, with no hook event. A Desktop session's
  workloads were listed alongside the CLI ones (`background` and `foreground`, client `desktop`).
* The first rerun stalled in the harness, not in Power Guard: after `SIGKILL` the `claude`
  process stayed in the macOS "exiting" state for over an hour and the script waited for it
  without a limit. The script now waits at most 15 s.

Passing in the first run and unaffected by the fixes: single turn (workload, both assertions
owned by the daemon, exactly one display assertion, removed on Stop), successive turns (grace
covers the gap), background shell after Stop (held past the 20 s grace while the task ran,
verified with `pmset`, removed when Claude finished).

### Real system deployment (`scripts/power-guard-deploy.sh`)

* `audit` and `preview` listed the four legacy keep-awake handlers, the running legacy
  `caffeinate -diu -t 14400` processes and the user's own unrelated `caffeinate`, which was
  left untouched throughout.
* `apply` → `rollback` → `apply`: rollback restored the 1.1.1 app and helpers, removed the
  launch agent and the Power Guard assertions, and restored the four legacy handlers exactly;
  `settings.json` was otherwise identical. Re-apply removed them again only after the service
  was verified running.
* Upgrade in place to the fixed build: the running daemon noticed its replaced executable, logged
  `stopped reason=executable-updated`, and launchd started the new version in the same second;
  `pmset` showed the assertions owned by the new process.
* A Desktop Code-tab session appeared as a `desktop` workload alongside CLI ones.

### Screen lock end-to-end (`idle_lock_monitor.sh`, no synthetic input)

Lock and screen-saver state come from the session (`CGSSessionScreenIsLocked`,
`ScreenSaverEngine`), not from assertion output. Analysed with `analyze_idle_lock.py`. This Mac:
screen saver after 3600 s, password 5 s after it, display sleep on AC after 180 minutes.

* **Run 1 (14:18–15:33): inconclusive.** Assertions were held throughout, but the longest
  stretch without input was 1776 s, and an unrelated `caffeinate -di` held display sleep.
* **Run 2 (15:42–17:15): invalid.** The Mac was unplugged and its lid closed. It slept (lid
  close sleeps regardless of assertions) and locked normally. Power Guard kept the same
  background workload through 5 sleep/wake cycles and held again after each wake.
* **Run 3, held (17:16–19:10)**, on AC with the lid open and no other display assertion. A
  90-minute Claude background task kept running after the session's turn ended, which is the
  case the old hooks released. There was no input for up to 6832 s, the Mac never slept, and
  the screen never locked. The screen saver never ran.
* **Run 3, scheduled wakeup.** The session's next scheduled check (a Claude cron 18 minutes
  away) gave a system-only hold from 18:49 (display assertion released) and a full hold
  again from 18:57, 10 minutes before it fired, as designed (`wakeupLeadSeconds` 600).
* **Run 3, released (19:10–20:33).** Display assertion released at 19:10:18, with no other
  display assertion. **The screen locked at 19:37:58**, 27.7 minutes after the release and
  2 h 21 min after the last input. The screen saver process never ran.

**What this shows and what it doesn't.** Without input, the screen stayed unlocked for
1 h 54 min while Power Guard held, and locked 28 minutes after it released. 21 s before the
lock, powerd's own lid-open "user is active" assertion reached its 3-hour limit (the lid was
opened at 16:38, and this Mac's display-sleep setting is 180 minutes). That assertion covered the
whole held phase, so this run cannot separate Power Guard's effect from it. The lock
also did not follow the 60-minute screen saver timer. A conclusive run holds for longer than
3 hours after the last input or lid opening, then releases.

**Owner decision (2026-11-30).** The owner explicitly waived that extended run (about 5 hours
unattended). Release was approved on the functional, regression, live acceptance and
unattended evidence above. The owner accepted the residual uncertainty: on this Mac's current
macOS inactivity configuration, the screen not locking during work cannot be attributed
conclusively to the Power Guard. **The screen-lock end-to-end test is recorded as waived, not
as passed**, and does not block the release.

## Results — v1.1.1 (2026-11-28, macOS 27.2, Apple silicon, one built-in display 1728 × 1117 pt)

### Automated

| Suite | Result |
|---|---|
| Unit tests (`swift test`) | **161 / 161** passed (9 new in `DashboardLayoutTests`) |
| Dashboard layout check (`ClaudeStatus --layout-check`, real `DashboardView` offscreen) | **passed** — 74 checks: 0–24 sessions, growth 190 → 265 → 523 → 766 → 1375 → 1619 pt for 1/2/6/10/20/24 sessions on a 3000 pt display, removal and re-addition reproducing fresh heights, health warning (+108 pt, wraps, no scrolling), 24 sessions at 900/700/520/300 pt scrolling inside a panel that fits, a window left taller than its content shrinking back (10 → 2 sessions: 766 → 265 pt), light and dark |
| Integration / installer round trip / upgrade 1.1.0 → 1.1.1 → rollback | **65 / 65**, **24 / 24**, **25 / 25** (also 25 / 25 from 1.0.2) |
| Isolated hook self-test | **12 / 12** |
| Static analysis, gitleaks (tree) | clean |
| Performance (`scripts/perf.sh`, isolated, 50 sessions, 120 s idle) | idle CPU 0.033 % (1.1.0: 0.040 %), 19 MB footprint, event → indicator median 77 ms, hook median 4.9 ms, start-up 101 ms, bundle 3.5 MB — unchanged within noise |

### Real menu bar panel (`dashboard_layout.py`, isolated TEST instance, one click by a person)

The same sequence was run against the v1.1.0 build (`--report-only`) and the v1.1.1 build,
each in the real `MenuBarExtraWindow`, with the panel left open while sessions were added
and removed. Heights are of the panel window in points; usable height of the display below
the menu bar 1005 pt.

| Step | v1.1.0 panel | v1.1.0 session list | v1.1.1 panel | v1.1.1 session list |
|---|---|---|---|---|
| 1 session | 190 | 39 of 46 pt visible, scrolls | 211 | 46 pt, all rows, no scrolling |
| 2 sessions | (panel closed) | | 258 | 93 pt, no scrolling |
| 6 sessions | 190 | 47 of 351 pt, scrolls | 529 | 351 pt, no scrolling |
| 10 sessions | (panel closed) | | 745 | 567 pt, no scrolling |
| 20 sessions | 190 | 26 of 1107 pt, scrolls | 987 | 809 of 1107 pt, scrolls (fills the screen) |
| 24 sessions | 190 | 26 of 1323 pt, scrolls | 987 | 809 of 1323 pt, scrolls |
| removals while open (24 → 10 → 6 → 2 → 0 requested) | 190 | 39 pt, scrolls | 987 → 620 → 451 → 240 → 234 | natural height each time |
| health warning, 6 sessions | 190 | 26 pt, scrolls | 545 (vs 529) | 351 pt, no scrolling |
| dark appearance, 6 sessions | 190 | 47 pt, scrolls | 529 | 351 pt, no scrolling |
| usable height limited to 520 pt, 10 sessions | 190 | 47 pt, scrolls | 504 | 326 of 567 pt, scrolls |
| limit removed again | 190 | 47 pt, scrolls | 745 | 567 pt, no scrolling |

In every v1.1.1 step the panel window's height equalled the dashboard's natural height
(header + list + health + footer, within 2 pt): no blank space, no clipped row, and header,
health and footer on screen. The panel was on the display that shows its menu bar item.

The v1.1.0 run confirms the root cause: the panel sizes to its content's ideal height and the
`ScrollView` asked for almost none, so the list got 26–47 pt whatever the number of sessions.
A first v1.1.1 build grew correctly but did not shrink: after removals the panel kept 987 pt
with the dashboard centred in blank space (the `MenuBarExtra` window grows but never
shrinks by itself). The dashboard now sets the panel height itself; the run above is of that
build.

109 checks were evaluated; 5 failed, none because of the panel's layout:

* Four removal checks expected exactly 10, 6 and 2 remaining rows and compared them with the
  fresh 10/6/2-session panels. **Clear Finished**, which the test uses to remove ended
  sessions, also hides completed sessions whose process still runs (documented behaviour), so
  fewer rows remained. The panel still matched the dashboard's natural height after every
  removal. The script now reads the remaining count from the state and checks natural height
  and shrinking; row-for-row equality after removals is covered by `--layout-check`.
* "Panel stayed open": the panel closed once by itself during the removals, and the person
  reopened it. The same happened in the v1.1.0 run (three consecutive steps, without any of
  the new sizing code) and in the first v1.1.1 run, so it is not caused by this change. The
  cause is not yet known; the probe now keeps a window-event log for the next run.
* The test instance showed "Hook executable missing" in its health section because the
  driver called `install-helpers` without `--from` (events still reached the app through the
  bundle's hook). Fixed in the driver; it now checks that step.

### Real menu bar panel — corrected driver and panel-close investigation (2026-11-28)

Fresh `scripts/build.sh` bundle (1.1.1 plus the probe changes), isolated TEST instance, one
display, usable height 1005 pt.

**Full sequence (`dashboard_layout.py`): 111 checks, 0 failed.** The panel stayed open for the
whole sequence. Health showed no missing-helper warning, so the panel is 21 pt shorter than in
the run above.

| Step | Panel (pt) | Session list |
|---|---|---|
| 0 sessions | 213 | empty-state message |
| 1 / 2 / 6 / 10 sessions | 190 / 237 / 508 / 724 | natural height, no scrolling |
| 20 / 24 sessions | 987 / 987 | 830 of 1107 / 830 of 1323 pt, scrolls (fills the screen) |
| removals while open (24 → 7 → 4 → 1 → 0 listed) | 987 → 599 → 430 → 219 → 213 | natural height each time; back to the empty-state height |
| 6 sessions light / dark / health warning | 508 / 508 / 529 | no scrolling |
| 10 sessions, usable height 520 pt / restored | 504 / 724 | 347 of 567 pt, scrolls / no scrolling |

In every step the panel matched the dashboard's natural height within 2 pt and fitted on the
display of its menu bar item.

**Close investigation.** Each row is a separate run with the panel open:

| Run | Label changes | Status item relayouts | Closes | Cause recorded |
|---|---|---|---|---|
| Full sequence | 17 | 63 | 0 | — |
| `--close-probe` 1 | 42 | 132 | 0 | — |
| `--close-probe` 2 | 42 | 134 | 1 | mouse-down outside the app 158 ms before the panel was found hidden |
| Finder brought to the front, no click (probe 1) | — | — | 0 | panel resigned key, app inactive, panel stayed open |
| Deliberate click on the desktop (probe 2) | — | — | 1 | resign key, mouse-down 2 ms later, hidden 84 ms after the mouse-down |

The status item was 72–89 pt wide and moved by up to 27 pt. Within each run the same three
`NSStatusBarWindow` window numbers and the same panel window appear in every event, so neither
the status item nor the panel was recreated. The earlier closes (v1.1.0: reported closed for
three steps while sessions were added; v1.1.1: once during removals in each run) predate the
input log. The only earlier run that listed windows at the close (second v1.1.1 run) matches a
dismissal: the panel window existed but was hidden, and three status bar windows were present
as usual.

Observation, not changed here: the panel keeps the horizontal position it opened at. When
the menu bar item's width changes while it is open, the item moves (here by up to 27 pt) and
the panel no longer sits exactly under it until it is reopened.

## Results — v1.1.0 (2026-11-27, macOS 27.2, Apple silicon; Claude Code CLI 2.1.325; Claude Desktop with bundled Claude Code 2.1.330)

### Automated

| Suite | Result |
|---|---|
| Unit tests (`swift test`) | **151 / 151** passed (45 new: `RemediationV110Tests` 33, `RecordedSequenceTests` 12 replaying 15 recorded Desktop/CLI sequences) |
| Integration (`scripts/integration-test.sh`) | **65 / 65** |
| Installer round trip | **24 / 24** |
| Upgrade 1.0.2 → 1.1.0 → rollback → upgrade (`scripts/upgrade-rollback-test.sh`) | **25 / 25** |
| Installed hook self-test (`claude-status-ctl selftest`) | **12 / 12** |
| Static analysis (shellcheck, Python compile, JSON fixtures), gitleaks (tree + full history) | clean |

### Compatibility matrix (v1.1.0)

VERIFIED = exercised live against a real client with the installed 1.1.0 (or, where noted,
recorded live and replayed through the 1.1.0 state machine); PARTIAL = part of the scenario
cannot be exercised or is not reported by Claude Code; NOT TESTED = not run.

| Scenario | Desktop (Code tab, 2.1.330) | CLI (2.1.325) |
|---|---|---|
| Foreground working and completion | VERIFIED | VERIFIED |
| Background shell execution | VERIFIED | VERIFIED |
| Multiple background tasks | VERIFIED — 2 → Continuing → 1 → Continuing → Complete | VERIFIED — same |
| Automatic continuation | VERIFIED (`UserPromptSubmit`, shown *Working — Continuing*) | VERIFIED |
| Background task failure (`exit 3`) | VERIFIED | VERIFIED |
| Background task cancellation (`TaskStop`) | VERIFIED (same turn; recorded + replayed) | VERIFIED (next turn) |
| Foreground cancellation | PARTIAL — Stop button: no `Stop` event; internal-agent `SubagentStop` in 3 of 4 runs → *Unknown — Possibly interrupted*; otherwise time-bounded | PARTIAL — Esc fires no event during a tool or text; *Working* until the next prompt or the time bound (verified) |
| Background subagents | VERIFIED (incl. "subagent active" evidence) | VERIFIED (incl. two concurrent) |
| Background monitor | VERIFIED (type `monitor`) | VERIFIED (reported as `shell`) |
| Scheduled continuation (one-shot) | VERIFIED — *Continuation scheduled — continues at 11:43* → fired → Complete; cancellation with `CronDelete` | VERIFIED — same, incl. cancellation |
| Permission requests | PARTIAL — request → *Waiting — Approval required* (live on 1.1.0, kept after `permission_prompt`); approval by a person while a background task ran → Working → Complete (recorded live earlier the same day, replayed through 1.1.0); denial from the Desktop UI not exercised (the harness never answers prompts) | PARTIAL — request → Waiting; decline with Esc (no event, stays Waiting, next prompt resolves) verified; approval not exercised (never approved by the harness) |
| User-input requests (`AskUserQuestion`) | VERIFIED — *Waiting — Question for you* (kept after `permission_prompt`) → answered by a person in the Desktop UI → Working → Complete | VERIFIED — answer → Working → Complete; cancel with Esc (no event, stays Waiting) |
| Multiple concurrent sessions | VERIFIED (3 fixtures + 5 other sessions) | VERIFIED (two sessions in one folder, separate rows) |
| Existing session discovery | VERIFIED — sessions running before the upgrade/restart listed with their state; a Desktop process with no event listed as *Unknown — Not observed* | VERIFIED |
| Application restart and recovery | VERIFIED — SIGKILL + relaunch during the soak, states identical | VERIFIED — same |
| Clear Finished and retention | VERIFIED — see below | VERIFIED — see below |
| Extended-duration monitoring | VERIFIED — 24-minute background task during the soak | VERIFIED — 31-minute soak |
| MCP elicitation, agent teams | NOT TESTED | NOT TESTED |

### CLI acceptance (`cli_acceptance.py`, installed 1.1.0): **31 passed, 0 failed, 0 skipped**

basic (3), permission request / decline / next prompt / declined tool did not run (4),
question answer and cancel (3), two background tasks with one failing (4), background
cancellation (2), background subagent (2), monitor (2), scheduled wakeup with time, firing and
cancellation (3), Esc during a tool (2), Esc during text (2), two concurrent sessions in one
folder + SIGKILL mid-turn → *Unknown (process exited)* (3), `/exit` → ended (1).

### Desktop acceptance (dedicated sessions, installed 1.1.0)

| Scenario | Labels derived by Claude Status (live) |
|---|---|
| Two background tasks, one failing | Working → Working — Background (2) → Working — Continuing → Working — Background (1) → Working — Continuing → Complete |
| Stop during a foreground Bash call | Working — Running tool; no event followed (this run) → time-bounded (partial after 11 min) |
| Background subagent | Working — Background (subagent) → "subagent active" → Working — Continuing → Complete |
| Scheduled one-shot wakeup | Continuation scheduled — "Claude continues at 11:43" → (11:43:01) Working — Continuing → Complete |
| Monitor | Working — Background (monitor) → Working — Continuing → Complete |
| Stop during text generation | Working → Unknown — Possibly interrupted (1 s after the internal-agent event) |
| AskUserQuestion | Waiting — Question for you (kept after `permission_prompt`) → answered in the UI → Working → Complete |
| Permission request (`touch` outside the allow-list) | Waiting — Approval required (kept after `permission_prompt`) |
| Activity after Clear Finished | hidden session → shown again on its next event → Complete |

### Clear Finished on the real system (installed 1.1.0)

`claude-status-ctl clear-finished` (the same `SessionMaintenance` code as the dashboard
button) with 15 records: removed 8 (ended sessions and two CLI test sessions whose process had
exited), hid 3 finished Desktop test sessions whose processes were running, and kept every
running session untouched (a foreground turn, two CLI/Desktop sessions with background work —
one of them a long-running project session — and an already hidden one). A hidden test session
reappeared on its next event. Retention, the 200-record bound and Unknown/background
protection are covered by unit and integration tests.

Earlier runs in the same session (recorded, replayed by `RecordedSequenceTests`): background
cancellation in the same turn, schedule cancellation, Stop during a tool followed by the
internal-agent event, approval granted by a person while a background task ran.

### Extended-duration monitoring (`soak.py`, installed 1.1.0)

**PASS — 31.0 minutes, 0 failures** (installed 1.1.0, Desktop and CLI concurrently, five
other Claude sessions running). Sanitized transitions (`soak.jsonl`, id prefixes only):

| Time | Session | Derived status |
|---|---|---|
| 0 s | Desktop fixture A | Working — Background (24-minute background task started just before) |
| 0 s | Desktop fixture B | Complete (idle for the whole run) |
| 10 s → 16 s | CLI | Working → **Working — Background** (26-minute background task) |
| 65 s → 372 s | CLI | 5-minute foreground Bash call: Working (shown *Continuing*, because the prompt was typed while background work was pending — the documented ambiguity) for 300 s, never Unknown |
| 372 s | CLI | Working — Background |
| 485 s | — | Claude Status **SIGKILLed and relaunched**: all watched sessions identical before and after |
| 372 s → 1573 s | CLI | **Working — Background for 20 minutes without a single hook event**, report age growing |
| 1001 s → 1006 s | Desktop fixture A | background task exited → Working — Continuing → **Complete** |
| 1573 s → 1583 s | CLI | background task exited → Working — Continuing → **Complete** |
| 1860 s | CLI | `/exit` → ended |

Checks: never Complete while a background task ran, never Unknown or Error while the
processes ran, foreground tool shown Working for its full 300 s, state identical across the
restart, Complete after each background task, idle session Complete throughout, session ended
after `/exit`, harness processes and test tasks cleaned up. An earlier attempt was discarded
because of a harness bug (it compared a state sampled before its own prompt); it is not
counted.

Root cause of the 1.0.2 "25-minute recording exited 143": the read-only recorder was started
with a 25-minute duration and deliberately stopped with `kill` (SIGTERM → 143) after 19.6
minutes when that assignment finished. It never completed and is not counted as a soak test.

### Upgrade on the real system (1.0.2 → 1.1.0, eight Claude sessions running)

`scripts/install.sh --skip-build`: `~/.claude/settings.json` SHA-256 unchanged
(`c446e458…`), hooks healthy (12 events, no duplicates), helpers replaced atomically while
sessions ran, preferences unchanged (none customised), app 1.1.0 arm64, self-test 12/12;
every running session kept its state (including a long-running Desktop session that showed
*Working — Background · reported 20m ago* immediately).

### Measurements (Apple silicon, release build) — compared with 1.0.2

Same harness, same machine, run side by side (`scripts/perf.sh --idle-seconds 300`, isolated
instance with 50 sessions; `--bundle` pointed at the published, checksum-verified 1.0.2 app):

| Metric | 1.0.2 | 1.1.0 |
|---|---|---|
| App idle CPU (300 s window, incl. the periodic process scan) | 0.040 % | **0.040 %** |
| App memory (physical footprint) | 20 MB | **19 MB** |
| Event → indicator (hook start to published state, 20 events) | median 71 ms | **median 71 ms**, max 77 ms |
| Hook, process spawn to exit (200 runs, from Python) | median 6.2 ms | **median 6.3 ms**, p95 7.3 ms |
| App start-up to first published state (50 sessions) | 245 ms | 106–356 ms (three runs) |
| Session record | 427–646 bytes | 474–725 bytes |
| Bundle (arm64) | 2.8 MB | 3.3 MB |

Installed app on the real system (Desktop + CLI sessions running): hook internal processing
over 418 real events median 1.3 ms, p95 2.7 ms, max 7.4 ms, 0 failures; a quiet 60 s window
0.067 % CPU; a 10-minute window with live sessions 0.18 % average, 28 MB footprint. Runtime
storage is bounded: at most 200 records (< 1 KB each) and a hook log of 2 × 256 KB.

Regressions found and fixed during this validation (both measured on the installed app):
1. 1.1.0 development builds republished the session list on every refresh because raw
   seconds were part of session equality (0.66 % CPU during active monitoring) — fixed,
   regression test added.
2. Present since 1.0.0: after the dashboard had been opened once, its one-second timer kept
   redrawing the hidden panel (sampling showed `DashboardView` / `SessionRow` updates with no
   window on screen; 0.57 % → 0.18 % average after the fix, 0.067 % in a quiet minute). The
   fix follows the panel window's occlusion state; it was verified by measurement and
   sampling, not by an automated UI test.

One isolated run measured 0.257 % / 55 MB once; it did not reproduce in four further runs and
is reported here for completeness.

## Results — v1.0.1 / v1.0.2 (historical) (2026-11-26, macOS 27.2, Claude Code CLI 2.1.325, Claude Desktop with bundled Claude Code 2.1.330)

### Automated

| Suite | Result |
|---|---|
| Unit (`swift test`) | 106 / 106 passed (1.0.2) |
| Integration (`scripts/integration-test.sh`) | 65 / 65 passed (adds real-hook + real-app background scenarios and unobserved-session discovery) |
| Installer round trip (`scripts/installer-roundtrip-test.sh`) | 24 / 24 passed |
| `claude-status-ctl selftest` against the installed hook | 8 / 8 passed |

### Reproducing the 1.0.0 defect

Observed with 1.0.0: a Desktop session's response finished (`Stop`) while a background command
it had started kept running; Claude Status showed it as Complete. After the finished sessions
were cleared, the still-running session had no record and fired no further event while waiting
for the command, so the dashboard said "No active sessions" and "Monitoring active" while
counting it only as an "unobserved process". The hook log showed the session's hooks had
executed normally (177 events, ending with `Stop` and `SubagentStop`); Claude Code's own
per-process registry also reported that session as `idle`.

### Real Claude Desktop (Code tab) — dedicated test session, v1.0.1

Harmless bounded commands only (`sleep 45`, `sleep 100; exit 3`, `sleep 600`). Hook-log
evidence lines are shown as recorded (type and status only).

| Step | Hook events (evidence) | Claude Status |
|---|---|---|
| Prompt; two Bash calls with `run_in_background` | `UserPromptSubmit`, 2 × `PreToolUse`/`PostToolUse` | Working |
| Response finishes, both commands running | `Stop bg=2(shell:running,shell:running)`, then `SubagentStop … bg=2` (internal agent) | **Working — Background** (1.0.0: Complete) |
| `sleep 45` exits; Claude resumes by itself | **`UserPromptSubmit`** (no prompt typed) | Working |
| Continuation reply ends | `Stop bg=1(shell:running)` | **Working — Background** |
| `sleep 100; exit 3` fails; Claude resumes | `UserPromptSubmit` | Working |
| Reply ends, nothing left | `Stop bg=0` | **Complete** |
| Cancellation: `sleep 600` in background, then stopped with TaskStop | `Stop bg=1` → `UserPromptSubmit`, `PreToolUse`/`PostToolUse`, `Stop bg=0` | Working — Background → Working → Complete |
| Concurrent with the CLI test below | both sessions `bg=1` at the same time | both Working — Background, tracked separately |
| Running sessions with no event since the app started (incl. the defect's session) | none | **Unknown — Not observed**, coverage "3 of 5 running sessions observed" |
| The defect's own session, still waiting on its background command (observed passively, never prompted) | its first event after installing 1.0.1: `SubagentStop … bg=1(shell:running)` | 1.0.1: correlated (coverage 4 of 5) but Unknown; **1.0.2: Working — Background · foreground not yet observed** |

### Real Claude Code CLI (`scripts/acceptance/cli_acceptance.py`, 16 / 16 passed, 1 skipped)

| Scenario | Observed |
|---|---|
| Session start, prompt, completion | `SessionStart` → Idle, `UserPromptSubmit` → Working, `Stop` → Complete; client `cli` |
| Permission | `PermissionRequest` → **Waiting** → approved → Working → Complete; the tool really ran |
| Background command | approval → `Stop` with `background_tasks=[{type: shell, status: running}]` → **Working — Background**; command exits → **`UserPromptSubmit`** → Working → `Stop bg=0` → **Complete** |
| Interrupt during text generation (Esc) | No hook event for 80 s; shown Working (never Complete). Platform limitation, documented |
| Interrupt during a tool | Skipped: the model did not start the test command |
| `/exit` | `SessionEnd` (`prompt_input_exit`) → ended |
| SIGKILL mid-turn | No `SessionEnd`; **Unknown — Claude process exited without ending the session** |
| From 1.0.0 (unchanged code paths) | SIGTERM → `SessionEnd`; `claude -p --model <nonexistent>` → `StopFailure` (`model_not_found`) → Error; print mode entrypoint `sdk-cli` → CLI |

### Real Claude Desktop — from 1.0.0 (unchanged code paths)

| Scenario | Observed |
|---|---|
| A Desktop session started **before** installation | Picked up live via the settings file watcher (no restart); confirmed again in 1.0.1 for a session started 17 h before installation |
| Permission request | Waiting → approved → Working → Complete |
| Existing hooks | Keep-awake hook still works; all pre-existing handlers byte-identical |

### Installation lifecycle (real system)

| Step | Result |
|---|---|
| Install | Settings diff purely additive (0 lines removed, 112 added); mode 0600 kept; `verify-preserved` PASS; backup written |
| Update (`scripts/update.sh`) | Hooks already installed → **no write** to settings |
| Uninstall (`scripts/uninstall.sh`) | Settings **byte-identical** to the pre-install file; app moved to Trash; helpers removed; login item disabled; state kept |
| Reinstall | Healthy; preserved; login item enabled |

### Measurements (Apple silicon MacBook Pro, release build)

| Metric | Value |
|---|---|
| Idle CPU (120 s window, incl. the periodic Claude process scan) | 0.04 s CPU = **0.03 %** average (1.0.1) |
| Memory | 18.5–20 MB physical footprint (1.0.1) |
| Hook end-to-end, process spawn to exit (100 runs) | median 5.3 ms, p95 6.3 ms, max 9.9 ms |
| Hook internal processing, real events (n = 135) | median 2.5 ms, p95 3.7 ms, max 4.6 ms; 0 failures |
| Event → indicator update (10 runs) | median 64 ms, max 67 ms (includes 50 ms debounce) |
| App bundle | 2.7 MB (arm64 only, 1.0.1) |


## Visual review

`ClaudeStatus --render-snapshots DIR` renders the menu bar label for every aggregate state and
the dashboard with sample sessions in light and dark appearance (`docs/images/`). Since 1.1.1
the dashboard images go through the same view and sizing code as the menu bar panel (before,
they bypassed the scroll view and so hid the squeezed-panel defect). Offscreen rendering is
not proof of the panel's behaviour: that is established by `dashboard_layout.py` against the
real panel (results above). AppKit buttons render as placeholders in `ImageRenderer`.
