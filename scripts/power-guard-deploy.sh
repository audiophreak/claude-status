#!/usr/bin/env bash
# Install, upgrade and roll back Claude Status with the Power Guard on this Mac.
# Idempotent; no sudo; never edits settings.json except through claude-status-ctl's verified,
# backed-up, concurrency-checked edits.
#
# usage:
#   scripts/power-guard-deploy.sh audit                 what is installed and running, what would change
#   scripts/power-guard-deploy.sh preview               build if needed, then dry-run every change
#   scripts/power-guard-deploy.sh apply [--skip-build]  snapshot, install/upgrade, verify, migrate old keep-awake hooks
#   scripts/power-guard-deploy.sh rollback [SNAPSHOT]   restore the snapshot taken by apply (default: newest)
source "$(dirname "$0")/lib.sh"

ACTION="${1:-audit}"; shift || true
SNAP_ROOT="$STATE_ROOT/backups/deployments"
PG_BIN="$BIN_DIR/claude-power-guard"
PLIST="$HOME/Library/LaunchAgents/io.github.audiophreak.ClaudeStatus.PowerGuard.plist"
UID_NUM="$(id -u)"

installed_version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALL_APP/Contents/Info.plist" 2>/dev/null || echo none; }
sha() { [[ -f "$1" ]] && shasum -a 256 "$1" | cut -c1-12 || echo "-"; }

audit() {
  info "Claude Status deployment audit"
  echo "  repository version:   $VERSION ($(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo '?'))"
  echo "  installed app:        $(installed_version) at $INSTALL_APP"
  echo "  app running:          $(app_running && echo yes || echo no)"
  for t in claude-status-hook claude-status-ctl claude-power-guard; do
    local b="-"
    [[ -f "$APP_BUNDLE/Contents/Helpers/$t" ]] && b="$(sha "$APP_BUNDLE/Contents/Helpers/$t")"
    printf '  helper %-20s installed %s · built %s\n' "$t" "$(sha "$BIN_DIR/$t")" "$b"
  done
  echo "  launch agent plist:   $([[ -f "$PLIST" ]] && echo present || echo absent)"
  if launchctl print "gui/$UID_NUM/io.github.audiophreak.ClaudeStatus.PowerGuard" >/dev/null 2>&1; then
    echo "  launch agent:         $(launchctl print "gui/$UID_NUM/io.github.audiophreak.ClaudeStatus.PowerGuard" | awk -F' = ' '/^\tstate|^\tpid/ {printf "%s=%s ", $1, $2}' | tr -d '\t')"
  else
    echo "  launch agent:         not loaded"
  fi
  if [[ -x "$CTL" ]]; then
    ctl verify-hooks || true
    ctl audit-keepawake 2>/dev/null || echo "  (installed ctl predates audit-keepawake)"
  fi
  [[ -x "$PG_BIN" ]] && { "$PG_BIN" status || true; }
  echo "  pmset (Claude / caffeinate owners):"
  pmset -g assertions | grep -E 'Claude Power Guard|caffeinate|NoIdleSleepAssertion' | sed 's/^/    /' || echo "    none"
  echo "  snapshots: $(ls -1 "$SNAP_ROOT" 2>/dev/null | wc -l | tr -d ' ' || true) in $SNAP_ROOT"
}

preview() {
  [[ -d "$APP_BUNDLE" ]] || "$REPO_ROOT/scripts/build.sh"
  local BCTL="$APP_BUNDLE/Contents/Helpers/claude-status-ctl"
  info "preview (nothing is changed)"
  echo "  app:     $(installed_version) -> $VERSION"
  for t in claude-status-hook claude-status-ctl claude-power-guard; do
    cmp -s "$APP_BUNDLE/Contents/Helpers/$t" "$BIN_DIR/$t" && echo "  helper $t: unchanged" || echo "  helper $t: would be installed/replaced"
  done
  "$BCTL" install-hooks --dry-run --settings "$SETTINGS" --home "$STATE_ROOT"
  "$BCTL" install-power-guard --dry-run --home "$STATE_ROOT" || true
  "$BCTL" migrate-keepawake --dry-run --settings "$SETTINGS" --home "$STATE_ROOT"
}

snapshot() {
  local stamp dir
  stamp="$(date +%Y%m%d-%H%M%S)"
  dir="$SNAP_ROOT/$stamp"
  mkdir -p "$dir/bin"
  chmod 700 "$SNAP_ROOT" "$dir"
  for t in claude-status-hook claude-status-ctl claude-power-guard; do
    [[ -f "$BIN_DIR/$t" ]] && cp -p "$BIN_DIR/$t" "$dir/bin/$t"
  done
  [[ -f "$PLIST" ]] && cp -p "$PLIST" "$dir/launch-agent.plist"
  [[ -d "$INSTALL_APP" ]] && ditto "$INSTALL_APP" "$dir/app/$APP_NAME.app"
  # Reference copy for audit only: settings.json is never restored from it automatically.
  [[ -f "$SETTINGS" ]] && cp -p "$SETTINGS" "$dir/settings.json.reference" && chmod 600 "$dir/settings.json.reference"
  printf 'from_version=%s\nto_version=%s\ncommit=%s\ncreated=%s\n' "$(installed_version)" "$VERSION" \
    "$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)" "$stamp" > "$dir/manifest"
  echo "$dir"
}

apply() {
  local skip=0
  [[ "${1:-}" == "--skip-build" ]] && skip=1
  require_prereqs
  [[ $skip == 1 ]] || "$REPO_ROOT/scripts/build.sh"
  [[ -d "$APP_BUNDLE" ]] || die "no built bundle"
  local snap
  snap="$(snapshot)"
  info "snapshot: $snap"
  "$REPO_ROOT/scripts/install.sh" --skip-build
  CTL="$BIN_DIR/claude-status-ctl"
  info "verifying the Power Guard before touching the old keep-awake hooks"
  local ok=0
  for _ in $(seq 1 20); do
    if "$PG_BIN" verify >/dev/null 2>&1; then ok=1; break; fi
    sleep 0.5
  done
  [[ $ok == 1 ]] || die "Power Guard not verified; old hooks left in place. Roll back with: scripts/power-guard-deploy.sh rollback $snap"
  "$PG_BIN" verify
  info "replacing the superseded keep-awake hooks"
  local before after
  before="$(ls -1 "$STATE_ROOT/power/migrations" 2>/dev/null | sort | tail -1 || true)"
  ctl migrate-keepawake
  after="$(ls -1 "$STATE_ROOT/power/migrations" 2>/dev/null | sort | tail -1 || true)"
  if [[ -n "$after" && "$after" != "$before" ]]; then
    echo "$STATE_ROOT/power/migrations/$after" > "$snap/migration-record"
  fi
  ctl verify-hooks
  "$PG_BIN" status | head -8
  info "deployed $VERSION. Rollback: scripts/power-guard-deploy.sh rollback $snap"
}

rollback() {
  local snap="${1:-}"
  [[ -n "$snap" ]] || snap="$SNAP_ROOT/$(ls -1 "$SNAP_ROOT" 2>/dev/null | sort | tail -1 || true)"
  [[ -d "$snap" && -f "$snap/manifest" ]] || die "no snapshot found (looked for $snap)"
  case "$snap" in "$SNAP_ROOT"/2*) ;; *) die "unexpected snapshot path: $snap" ;; esac
  info "rolling back to snapshot $(basename "$snap") ($(grep from_version "$snap/manifest"))"
  # 1. Old keep-awake hooks back first, so there is no window without any keep-awake.
  if [[ -f "$snap/migration-record" ]]; then
    ctl restore-keepawake --record "$(cat "$snap/migration-record")"
  fi
  # 2. Stop the current service (releases its assertions).
  [[ -x "$CTL" ]] && { ctl uninstall-power-guard || true; }
  # 3. App bundle.
  if [[ -d "$snap/app/$APP_NAME.app" ]]; then
    quit_app
    local staged="$HOME/Applications/.$APP_NAME.app.rollback-$$"
    ditto "$snap/app/$APP_NAME.app" "$staged"
    trash_path "$INSTALL_APP"
    mv "$staged" "$INSTALL_APP"
  fi
  # 4. Helpers (atomic replace); remove the Power Guard helper if the snapshot had none.
  for t in claude-status-hook claude-status-ctl claude-power-guard; do
    if [[ -f "$snap/bin/$t" ]]; then
      cp -p "$snap/bin/$t" "$BIN_DIR/.$t.rollback-$$" && mv "$BIN_DIR/.$t.rollback-$$" "$BIN_DIR/$t"
    elif [[ "$t" == claude-power-guard && -f "$BIN_DIR/$t" && ! -L "$BIN_DIR/$t" ]]; then
      rm -f "$BIN_DIR/$t"
    fi
  done
  # 5. Launch agent as it was.
  if [[ -f "$snap/launch-agent.plist" ]]; then
    mkdir -p "$(dirname "$PLIST")"
    cp -p "$snap/launch-agent.plist" "$PLIST"
    launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null || launchctl kickstart -k "gui/$UID_NUM/io.github.audiophreak.ClaudeStatus.PowerGuard" || true
  fi
  CTL="$BIN_DIR/claude-status-ctl"
  ctl verify-hooks || warn "hook registration needs attention: run claude-status-ctl install-hooks"
  open -a "$INSTALL_APP" 2>/dev/null || true
  info "rolled back to $(installed_version)"
}

case "$ACTION" in
  audit) audit ;;
  preview) preview ;;
  apply) apply "$@" ;;
  rollback) rollback "$@" ;;
  *) die "usage: scripts/power-guard-deploy.sh audit|preview|apply [--skip-build]|rollback [SNAPSHOT]" ;;
esac
