# Security and privacy

## Modifying a user's global Claude Code configuration

Installing hooks edits the user-scope settings file (`~/.claude/settings.json`, or
`$CLAUDE_CONFIG_DIR/settings.json`), which affects every Claude Code session for that user.
Claude Status limits the risk:

- It only ever adds or removes its own handlers, recognised by the `claude-status-hook` command.
- The handler fails open (exit 0, no output, 5 s timeout, about 1 s maximum lock wait), so a bug or
  missing file cannot block prompts, tools, permissions or stopping.
- Each edit is preceded by a 0600 backup and verified (non-Claude-Status content must be
  identical). It is abandoned on concurrent modification, verified after writing, idempotent and
  reversible. Old backups are never restored automatically.
- Hooks registered in user settings run for every project. Claude Code holds back hooks in an
  untrusted folder until its trust dialog is accepted.

Claude Status is a local, single-user utility. It has no network code, opens no listening
ports, sends no telemetry and uses no cloud service. It needs no Accessibility, Screen
Recording, Full Disk Access or administrator privileges, and does not modify the Claude
Desktop bundle or use private APIs.

## Power Guard and physical security

The Power Guard (from 1.2.0) prevents idle display and system sleep while Claude Code works.
**While it holds the display, the screen saver and the idle screen lock do not start, so an
unattended Mac stays unlocked** during automated work and for the grace period (120 s)
after it. Anyone with physical access has the user's session, including running agents and
terminals. Mitigations and boundaries:

- Lock the screen manually when you step away. Manual lock, lid close, Sleep and Hot
  Corners always work. Only *idle* sleep is prevented.
- It never changes screen-lock or password settings, never bypasses MDM, never simulates
  keyboard or mouse input (no `UserIsActive` assertion), never wakes a sleeping display and
  never unlocks a locked Mac.
- Holds are bounded: interrupted, stale, ended and exited sessions release; background
  reports expire after 6 h; leases after their TTL (at most 7 days); missing metadata after
  15 min. A manual hold is the only open-ended hold, and you set it explicitly.
- Turn off **Also keep the display awake** (`preventDisplaySleep false`) to keep only the
  Mac awake and let the display lock normally. Pause or remove the service at any time.

Service security: per-user launchd agent with no root and no entitlements. It creates and
releases only its own assertions (released by macOS if it exits; a watchdog timeout if it
hangs) and never signals other processes. Control goes only through user-only files
(directory 0700, files 0600, atomic writes, `O_NOFOLLOW`, size limits). Lease labels are
reduced to tokens, lease PIDs must belong to the same user, and lease and Claude processes
are identified by PID plus start time. Its log and state contain no prompts, paths, project
names, commands or full session ids.

## Threat model

| Input | Trust | Controls |
|---|---|---|
| Hook payload (stdin JSON from Claude Code) | Untrusted | Bounded read (4 MiB retained, remainder drained), `JSONSerialization` only, strict allow-list of fields, session-ID charset `[A-Za-z0-9_-]{1,128}` (no path traversal), token validation for enums/tool IDs, absolute-path validation without control characters for `cwd`. Invalid optional fields are dropped; invalid required fields reject the event. |
| Hook environment | Semi-trusted | Only `HOME`, `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_DESKTOP_APP_VERSION`, `CLAUDE_PROJECT_DIR`, `CLAUDE_PID` (validated against a same-user `claude` process) and `CLAUDE_STATUS_HOME` (absolute path, tests only) are read. |
| Session records on disk | Untrusted on read | Size-bounded, `O_NOFOLLOW`, schema- and ID-checked; corrupt records are ignored by the app and replaced by the next event. |
| Power Guard control files (`power/`) | User-owned, untrusted on read | 0700 directories, 0600 files, `O_NOFOLLOW`, 64 KiB read limit, schema/UUID checks, clamped configuration, invalid lease files removed by exact name |
| `~/.claude/settings.json` | User data | Edited only through `HookConfigurator` (used by `claude-status-ctl` and, after an explicit confirmation, by the app's hook setup/removal), with the safeguards below. Otherwise read-only. |

Nothing derived from a payload is ever executed or passed to a shell. The hook never writes
to stdout or stderr and always exits 0, so it cannot block a prompt, alter a permission
decision, add context, or make Claude continue.

## Data minimisation

Stored per session: identifiers, timestamps, state, working directory, project / git
repository / worktree name, client type, Claude PID and start time, opaque in-flight
tool-use IDs with their tool names (for example `Bash`; needed to match permission requests),
counts, in-flight background tasks (opaque task ID, type label such as `shell`, and status
only), scheduled-wakeup counts and the next one-shot time computed from the cron expression,
and the documented enum values listed in `docs/ARCHITECTURE.md`. Never stored: prompts,
responses, tool inputs or outputs, background-task descriptions or command lines,
scheduled-task prompts, transcript paths, session titles, error details, credentials or any
other Claude configuration.

To list running sessions that have not sent an event, the app reads, for same-user processes
named `claude`, the executable path, parent processes, start time and working directory through
libproc. This is held in memory only, never written to disk, and no other process data (such as
arguments or environment) is read. Claude Code's own files (transcripts, `~/.claude/sessions`)
are not read. The hook log
contains event names, 8-character session-ID prefixes, results, timings and type labels only
(background-task counts with type labels and statuses, notification type, interrupt flag,
internal-agent flag, wakeup time).

`claude-status-ctl report` (for bug reports) numbers sessions instead of listing their IDs,
replaces project names with "project N", reports Claude Code versions as numbers only and
summarizes the hook log per event type; a final pass removes anything path-, UUID-, long-hex-
or e-mail-shaped and the user's name and home directory. Unit tests feed it records with
private names, paths and IDs and assert that none appears.

## Filesystem safety

* State root `~/Library/Application Support/ClaudeStatus` and subdirectories are 0700; all
  files 0600.
* Writes use a unique `O_EXCL | O_NOFOLLOW` temp file in the same directory, `fsync`, then
  `rename(2)`.
* All writers serialise on an advisory `flock`, with a 1 s bounded wait (fail open).
* Scripts delete only exact, expected paths; app bundles are moved to the Trash.
* Session record count is bounded (200); the hook log rotates at 256 KB; hook input is read up
  to 4 MB and parsed by a prefix scan beyond that; background-task and schedule arrays are
  capped.
* Process identity is PID **and** start time everywhere (PID reuse never matches).

## Security review (1.1.0)

Reviewed for this release: untrusted input (hook payloads are size-bounded and validated
field by field; cron expressions are parsed by a bounded parser with a 400-day search limit;
nothing is executed or passed to a shell), filesystem permissions and symlinks (`O_NOFOLLOW`,
0600/0700, exact-path deletes), race conditions (single `flock`, re-read under the lock for
cleanup, atomic `rename(2)`), PID reuse, resource exhaustion (bounds above), malformed /
duplicate / out-of-order events (unit-tested), logging privacy (labels only; sanitized
report), command injection (scripts quote all paths, never `eval` input), temporary files
(`mktemp`, removed by exact prefix), and installation/update integrity (signature, arch and
bundle-id checks in `rollback.sh`; checksum and provenance for releases).

## Settings modification safeguards

Structured order-preserving edit; preservation proof (`normalized(new) == normalized(old)`)
before writing; timestamped 0600 backup; concurrent-modification detection by re-reading
immediately before `rename(2)`; post-write verification; idempotent install; selective
uninstall that keeps later changes; no blind restore of old backups. Residual risk: a write by
another program in the microseconds between the final re-read and `rename(2)` would be
overwritten. Claude Code writes this file rarely, and every edit leaves a backup.

## Code signing

Release archives are built by the GitHub Actions *Release* workflow from a tagged commit, signed
**ad-hoc** (no Apple Developer ID), with the hardened runtime and no entitlements, and are **not
notarized**. As of 1.1.0 the maintainer has no Developer ID certificate or notarization
credentials (checked: no valid code-signing identity in the keychain, no `notarytool`
profile), and none will be bought without a decision to do so. Users who do not want to
approve an unnotarized download can build from source (no approval needed); Gatekeeper must
never be disabled. Each archive has a SHA-256 checksum and a GitHub build-provenance attestation
(`gh attestation verify <zip> --repo audiophreak/claude-status`). Local builds use a local Apple
Development identity if one exists, otherwise ad-hoc signing.

The app's **Set Up Claude Code Hooks…** action copies the two helper executables out of the
app bundle (as new files written by the app) to `~/Library/Application Support/ClaudeStatus/bin`,
so that Claude Code can run them from a stable path. It only does this after you confirm the
dialog, and it changes no system-wide security setting.

## Supported versions

Security fixes are made for the latest release only.

## Reporting a vulnerability

Please report privately via GitHub: **Security › Report a vulnerability**
(https://github.com/audiophreak/claude-status/security/advisories/new). Do not open a public
issue. Include the version, macOS version and reproduction steps, and do not include tokens,
prompts or settings files. This is a volunteer project: expect an acknowledgement within about a
week. Fixes are released as soon as practical, with credit if you would like it.
