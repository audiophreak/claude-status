# Claude Power Guard

The Power Guard keeps a Mac awake while local Claude Code work runs, and lets macOS idle
normally again once that work is done. It is part of Claude Status from 1.2.0.

It covers foreground turns, background shell commands, background subagents and monitors,
scheduled wakeups, several sessions at once (Claude Desktop's Code tab and the CLI), and
work Claude Code does not report, which you register explicitly with a lease.

## Why it exists

Claude Desktop already holds an Electron `NoIdleSleepAssertion` during a turn. That
assertion prevents idle *system* sleep only. The display still sleeps, the screen saver
still starts and the screen locks. That breaks automated GUI and browser testing.

The keep-awake hooks used before 1.2.0 were installed by hand, not by Claude Status. They
started `caffeinate -diu -t 14400` on `UserPromptSubmit` and killed it on `Stop`,
`StopFailure` and `SessionEnd`, one PID file per session. They failed in three ways:

1. **`Stop` is not the end of the work.** Claude Code fires `Stop` when the *foreground*
   response ends, while background commands, subagents and monitors keep running. Claude
   continues by itself when they finish. The hook log on the affected Mac had 144 turns
   that ended with background work still reported running (or not reported at all). In 23
   of them more than 60 minutes passed before the next turn, and nothing held the display.
   The screen saver starts after 60 minutes idle and locks 5 seconds later.
2. **A fixed four-hour cap** (`-t 14400`) ended long turns.
3. **`-u` declares user activity.** That simulates input rather than holding an assertion.

This matches the reported `pmset -g assertions` evidence: `PreventUserIdleSystemSleep 1`
from Electron, `PreventUserIdleDisplaySleep 0`, and no `caffeinate`.

## Architecture

```mermaid
flowchart LR
    C["Claude Code<br/>(Desktop or CLI)"] -- hooks --> H["claude-status-hook"]
    H -- "atomic write" --> S[("sessions/*.json")]
    S -- "directory event + every 10 s" --> D["claude-power-guard daemon<br/>(launchd agent)"]
    L[("power/leases, manual-hold.json,<br/>config.json")] --> D
    D -- "IOPMAssertionCreate…" --> P["macOS power management"]
    D -- "atomic write" --> T[("power/status/state.json")]
    T --> A["Claude Status.app<br/>(panel, preferences)"]
    P -- "IOPMCopyAssertionsByProcess<br/>(independent check)" --> A
```

- **No second tracker.** The daemon reads the same session store as the menu bar and
  evaluates it with the same code (`Presentation.evaluate`). The dashboard and the Power
  Guard always agree about what is running.
- **Persistent, supervised service.** It runs as the launchd agent
  `io.github.audiophreak.ClaudeStatus.PowerGuard` in `~/Library/LaunchAgents`, with
  `RunAtLoad` and `KeepAlive`, in the user's GUI session. It does not depend on the menu bar
  app or on Claude, and it needs no root privileges.
- **Direct IOKit assertions.** It creates `PreventUserIdleDisplaySleep` and
  `PreventUserIdleSystemSleep` assertions named **Claude Power Guard**, owned by the
  `claude-power-guard` process. It does not run `caffeinate` and never signals other
  processes. macOS releases the assertions by itself when the process exits or crashes.
  Each assertion also has a watchdog timeout (`kIOPMAssertionTimeoutKey`, 6 × the
  reconciliation interval, at least 60 s), renewed at every reconciliation. If the daemon
  hangs, the assertions expire.
- **Reconciliation, not event handling.** Each pass reads all inputs, decides, applies,
  reads the result back from macOS and publishes it. A pass runs 0.25 s after any change in
  `sessions/`, `power/` or `power/leases/`, and every 10 s. A pass depends only on the
  current files, the clock and process liveness. Duplicate, missing and out-of-order hook
  events therefore cannot leave a hold behind. They can only change *when* it ends, within
  the limits below.
- **Verification.** After applying, the daemon reads its own assertions back with
  `IOPMCopyAssertionsByProcess`. If they differ from the intent (an assertion timed out, or
  powerd restarted), it re-creates them and counts a recovery. The app and
  `claude-power-guard status` / `verify` repeat that check independently, for the
  daemon's PID with its start time. A "Verified" badge is therefore macOS's answer, not the
  daemon's claim.
- **Self-upgrade.** When the installed `claude-power-guard` binary is replaced (install,
  app update), the daemon notices at its next tick, releases its assertions, exits, and
  launchd starts the new binary. The grace-period timestamps are persisted, so a restart
  does not cut a grace period short.

## What holds, and at what level

`full` = display and system idle sleep prevented. `system` = system only (the display may
sleep and lock). Every rule applies only while the session's Claude process is alive
(checked by PID and start time, so a reused PID never counts).

| Situation | Holds | Ends |
|---|---|---|
| Foreground turn running | full | `Stop` / `StopFailure` / reported interrupt / process exit; or no hook event for 20 min (no tool running), 60 min (only Bash running), 2 h (another tool running): the same staleness limits the dashboard uses |
| Foreground turn with only Bash in flight, no hook event for 30 s, and **no live process started during the turn under the Claude process** | nothing | Esc / Stop cancelled the command, which Claude Code does not report. The command's shell (a child of the Claude process) is gone. |
| `Stop` with `background_tasks` still running (shell, subagent, monitor, workflow, teammate) | full | the next `Stop` reports them finished, the process exits, or the report is older than `backgroundMaxReportAgeSeconds` (6 h) |
| `Stop` **without** a `background_tasks` field (metadata missing: registry unreachable or an old Claude Code) | full | `unreportedBackgroundHoldSeconds` (15 min) after the turn. An explicitly empty array holds nothing |
| Subagent hook events (`agent_id`) after the main turn ended | full | 2 min after the last one, or as soon as a later `Stop` / `SubagentStop` reports the background registry |
| Waiting for approval or input, with background work or subagents running | full | as above |
| Waiting for approval or input, nothing running | nothing (unless `holdWhileWaiting`) | |
| One-shot wakeup due within 10 min (or up to 15 min overdue) | full | it fires (new turn) or becomes overdue |
| One-shot wakeup due in 10 min – 6 h | system | |
| One-shot wakeup further away; recurring schedules (`/loop`, crons) | nothing | |
| Lease (`claude-power-guard lease` / `run`) | full | lease released, its process exits, or TTL |
| Manual hold | full | released or its time is up |
| Unobserved Claude process, ended session, exited process, interrupted or stale turn | nothing | |

After the last workload ends, the hold continues for the **grace period** (120 s), so the
gap between a `Stop` and Claude's automatic continuation never releases the display. A
downgrade from full to system also waits for the grace period.

`preventDisplaySleep = false` turns every automatic `full` into `system`.
`enabled = false` turns automatic management off; a manual hold still works.

### Lifecycle events

Hook payloads and behaviour were checked against the official hooks reference
(<https://code.claude.com/docs/en/hooks>) and against events recorded from Claude Desktop's
Code tab (Claude Code 2.1.330) and the CLI (2.1.326). Both use the same registration in
`~/.claude/settings.json` and deliver the same events. Desktop identifies itself with
`CLAUDE_CODE_ENTRYPOINT=claude-desktop`.

| Event | Used for | Notes |
|---|---|---|
| `SessionStart`, `SessionEnd` | session begins / ends | `SessionEnd` releases at once (after grace) |
| `UserPromptSubmit` | a turn starts | Also fires for automatic continuations: a background task finishing, a wakeup firing, a background subagent reporting back |
| `PreToolUse`, `PostToolUse`, `PostToolUseFailure` | activity; `is_interrupt` ends the turn | A cancelled tool fires nothing; staleness limits cover it |
| `Stop` | foreground turn ends; **`background_tasks` and `session_crons`** decide what continues | `stop_hook_active` / continuation: activity after `Stop` reopens the turn, and the grace period covers the gap |
| `SubagentStart`, `SubagentStop` | subagent activity; `SubagentStop` also carries the parent's `background_tasks` | Internal agents (empty `agent_type`) after a Desktop Stop button mark the turn as possibly interrupted |
| `StopFailure` | turn ended on an API error | Background work reported earlier still holds |
| `PermissionRequest`, `Notification` | waiting states; `idle_prompt` ends a turn that never sent `Stop` | |
| `TaskCreated`, `TaskCompleted` | **not used** | They track task-list items (`TaskCreate` / `TaskUpdate`), not execution. A created task is not running work, and completing one says nothing about background processes |
| `TeammateIdle` | **not registered** | Agent-team teammates either run as their own Claude Code sessions (tracked individually) or in-process, where their tool events carry `agent_id` (subagent activity) and the lead's `Stop` lists them in `background_tasks` (type `teammate`) |
| `PostToolBatch`, `CwdChanged`, `FileChanged`, `PreCompact`, … | not needed | |

Claude Code fires **no** event when Esc or the Stop button interrupts a turn, when a
background task exits, or while a long tool runs. The Power Guard therefore never treats
silence as completion. It relies on the next documented event, on process exit, or on the
bounded staleness limits.

## Configuration

`~/Library/Application Support/ClaudeStatus/power/config.json`, all fields optional:

| Key | Default | Range |
|---|---|---|
| `enabled` | `true` | automatic management on/off |
| `graceSeconds` | `120` | 0 – 3600 |
| `reconcileSeconds` | `10` | 2 – 300 |
| `preventDisplaySleep` | `true` | hold the display (and so the screen saver and idle lock) too |
| `holdWhileWaiting` | `false` | hold while a session only waits for you |
| `wakeupLeadSeconds` | `600` | wakeups due sooner hold the display |
| `wakeupSystemHoldHorizonSeconds` | `21600` | wakeups due sooner hold system sleep |
| `wakeupOverdueToleranceSeconds` | `900` | |
| `backgroundMaxReportAgeSeconds` | `21600` | 0 = no limit |
| `unreportedBackgroundHoldSeconds` | `900` | |
| `subagentActivityWindowSeconds` | `120` | |
| `interruptedToolSeconds` | `30` | silence after which a Bash-only turn is checked for its processes; 0 = off |

Values outside the range are clamped. An unreadable file means defaults, and the health
status says so. Change settings with `claude-power-guard config set KEY VALUE`, or for the
common ones in **Preferences › Power Guard**.

## Commands

`claude-power-guard` is in `~/Library/Application Support/ClaudeStatus/bin/`.

```bash
PG="$HOME/Library/Application Support/ClaudeStatus/bin/claude-power-guard"
"$PG" status                 # state, workloads, intended vs verified assertions
"$PG" verify                 # exit 0 only if macOS reports exactly the intended assertions
"$PG" hold --for 2h          # manual keep-awake (also: --until-released)
"$PG" release                # end the manual hold
"$PG" disable | enable       # automatic management off / on
"$PG" config set graceSeconds 300
"$PG" run --label gui-tests -- ./run-ui-tests.sh      # hold for exactly the command's lifetime
id=$("$PG" lease acquire --label build --pid $$ --ttl 3h)   # until this shell exits, or 3 h
"$PG" lease release "$id"
```

### Leases: work Claude Code does not report

Claude Code reports background work it started itself. It does not see a process started
with `nohup … &`, `setsid`, `launchctl`, `open`, or a GUI test runner that detaches. Register
such work explicitly:

- `claude-power-guard run -- COMMAND` holds for exactly the command's lifetime. Exit status
  and signals pass through.
- `claude-power-guard lease acquire --pid PID --ttl DURATION` holds until that process exits
  (checked by PID **and** start time) or the TTL passes, whichever comes first. Without
  `--pid`, only the TTL ends it. The maximum TTL is 7 days.

Leases are files in `power/leases/` (mode 0600). Their label is reduced to a short token;
commands are never stored.

## Menu bar and Preferences

The panel has a Power Guard block under monitoring health:

- the headline (keeping display and Mac awake / Mac only / not holding / off / not running);
- **Verified** or **Not verified**: whether macOS reports exactly the intended assertions
  for the daemon's process. This is read back by the app itself;
- active sessions, background workloads, leases, the grace-period countdown, the manual
  hold, and when the last reconciliation ran;
- **Keep Awake** (1 hour, 4 hours, until released, release), **Pause / Resume Automatic**,
  and **Diagnostics…** (full status, copyable, and the log location).

Preferences › Power Guard: on/off, display on/off, grace period, service status,
install/repair, diagnostics.

## Security and reliability

- **Physical security.** While the Power Guard holds the display, the screen saver and the
  idle lock do not start. **An unattended Mac stays unlocked while Claude works and for the
  grace period after.** Anyone at the keyboard has your session, including Claude's
  terminal. Lock the screen yourself when you step away (Control-Command-Q, the Lock Screen
  menu item, or Touch ID button). Manual locking, closing the lid, Sleep from the Apple menu
  and Hot Corners always work: the Power Guard only prevents *idle* sleep. It never changes
  the screen-lock or password settings, never bypasses MDM, never simulates input, and never
  unlocks a locked Mac. If the Mac is already locked when work starts, it stays locked.
  To keep only the Mac awake and let the display lock normally, turn off **Also keep the
  display awake** (`preventDisplaySleep false`).
- **Least privilege.** User-level launchd agent, no root, no entitlements, no network, no
  listening sockets. Control is through files in `power/` (directory 0700, files 0600,
  written atomically, read with `O_NOFOLLOW` and a size limit). Only the account owner can
  change them.
- **Validated input.** Hook payloads are validated by the existing hook (size-bounded,
  strict). Lease ids must be UUIDs, labels are tokens, durations are bounded, configuration
  values are clamped, and lease PIDs must belong to the same user.
- **PID reuse.** Claude processes and lease processes are identified by PID plus start time.
- **Concurrency.** Session records are written under the store lock. Control files are
  written under `power/.control.lock`. Only one daemon runs per state root (`.daemon.lock`;
  a second instance waits). State is published with atomic renames.
- **Logs.** `logs/power-guard.log` records transitions only: level, counts, workload kinds
  and health. It contains no session ids, project names, paths, prompts or commands. It
  rotates at 256 KB (one previous file kept).
- **Hooks stay harmless.** The Power Guard adds no hooks. The Claude Status hook still
  exits 0, prints nothing and finishes in about 2 ms. If the daemon is not running, Claude
  is unaffected; only the keep-awake is missing, and the panel says so.
- **Unrelated assertions.** Only the daemon's own assertions are created or released.
  Other applications' assertions and other `caffeinate` processes are never touched. The
  one-time migration stops only the old hooks' own `caffeinate`: the process recorded in
  `~/.claude/keepawake/*.pid` whose kernel-reported command line is exactly
  `/usr/bin/caffeinate -diu -t 14400`, owned by you and re-parented to launchd.

## Installation, upgrade, rollback, uninstall

From a checkout:

```bash
scripts/power-guard-deploy.sh audit      # what is installed, running and held
scripts/power-guard-deploy.sh preview    # dry-run of every change
scripts/power-guard-deploy.sh apply      # snapshot, install/upgrade, verify, migrate old hooks
scripts/power-guard-deploy.sh rollback   # restore the newest snapshot (or pass its path)
```

`apply`:

1. Takes a snapshot in `backups/deployments/<timestamp>/`: the helpers, the launch agent
   plist, the installed app, and a reference copy of `settings.json`.
2. Runs `scripts/install.sh`, which installs the app and helpers, registers hooks
   (idempotent) and installs the launch agent.
3. Waits until `claude-power-guard verify` succeeds.
4. Only then removes the superseded keep-awake hooks. This is a structured, verified,
   backed-up settings edit. The removed handlers are recorded verbatim in
   `power/migrations/`. It also stops the old hooks' `caffeinate` processes.

`rollback` puts the old hooks back from that record first, so there is no gap without
keep-awake. It then unloads the service and restores the snapshot's app, helpers and
launch agent. `settings.json` is never overwritten from a backup.

Other paths:

- `scripts/install.sh` installs the Power Guard by default (`--no-power-guard` to skip).
  `scripts/uninstall.sh` unloads and removes it.
- `scripts/rollback.sh` to a release without the Power Guard removes the service. To a
  release with it, it reinstalls the service.
- The app's **Install Power Guard…** button installs the helper and the agent from the app
  bundle.
- Manual uninstall of only the service:
  `claude-status-ctl uninstall-power-guard` (unloads it, which releases its assertions,
  and removes the plist).

### Recovery

| Symptom | Fix |
|---|---|
| Panel: *Power Guard not running* | `launchctl kickstart -k gui/$(id -u)/io.github.audiophreak.ClaudeStatus.PowerGuard`, or **Repair Service…** in Preferences |
| *Not verified* | Run `claude-power-guard status`. The daemon re-creates lost assertions at the next pass; a persistent mismatch is reported there |
| Mac stays awake although nothing runs | Run `claude-power-guard status` and look at the workloads. `release` ends a manual hold; `disable` stops automatic holds at once |
| Mac slept during work | Check `status`. If the work was not reported by Claude Code (a detached process), use `run` or a lease |
| Remove everything | `scripts/uninstall.sh`, or `claude-status-ctl uninstall-power-guard` for the service only |

## Limitations

- **Interrupts are not reported** by Claude Code. Observed live (CLI 2.1.326): Esc during a
  foreground Bash command produced no hook event at all for minutes. The Power Guard
  detects that case from the processes. While only Bash is in flight, the hook has been
  silent for 30 s, and no process started during the turn is still alive under the Claude
  process, the hold ends (plus the grace period). Esc during text generation or during a
  non-Bash tool leaves no such evidence. Those keep holding until the next event, the
  Desktop internal-agent signal, or the staleness limit (20 min without a tool, 2 h with
  another tool).
- **Background tasks are reported at turn ends only.** If a background task exits and
  Claude does not resume, the hold lasts until the process exits or the report is 6 h old.
  Raise or remove that limit for longer runs, or use a lease.
- **Detached processes** started outside Claude Code's task registry are invisible without
  a lease.
- **Lid closed, low battery, thermal emergencies and explicit Sleep** still sleep the Mac.
  Idle-sleep assertions do not prevent them.
- **Sessions on other machines** (cloud, SSH, remote) run their hooks elsewhere.
- **A wakeup more than 10 minutes away** holds only system sleep, so the display may
  already be locked when it fires. Lower `wakeupLeadSeconds`, or use a manual hold, if a
  wakeup must find the screen unlocked.
- **Screen-lock prevention is not conclusively attributed.** Real tests show the assertions
  held and the screen unlocked for 1 h 54 min without input during Claude work, and the
  screen locking 28 minutes after release. During that run, macOS's own lid-open "user is
  active" assertion also covered the held phase. The lock did not follow the screen-saver
  timer. Lock behaviour can therefore also depend on macOS's own inactivity handling
  (display-sleep setting, lid and input activity). The conclusive extended test was waived for
  1.2.0; see `docs/TESTING.md`.
