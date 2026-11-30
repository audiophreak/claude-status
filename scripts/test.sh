#!/usr/bin/env bash
# Run the automated test suites. Never touches the real ~/.claude/settings.json or state.
# usage: scripts/test.sh [--unit-only]
source "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT" || exit 1
info "unit tests (swift test)"
swift test 2>&1 | tee "$REPO_ROOT/.build/unit-tests.log" | grep -E "Executed|error|failed" | sed -E 's/\x1b\[[0-9;]*m//g' | tail -3
grep -q "with 0 failures" "$REPO_ROOT/.build/unit-tests.log" || die "unit tests failed (see .build/unit-tests.log)"
[[ "${1:-}" == "--unit-only" ]] && exit 0
info "dashboard layout check (real DashboardView, offscreen; the production panel test is scripts/acceptance/dashboard_layout.py)"
swift build --product ClaudeStatus >/dev/null
"$(swift build --show-bin-path)/ClaudeStatus" --layout-check > "$REPO_ROOT/.build/layout-check.log" 2>&1 \
  || { grep FAIL "$REPO_ROOT/.build/layout-check.log"; die "dashboard layout check failed (see .build/layout-check.log)"; }
tail -1 "$REPO_ROOT/.build/layout-check.log"
info "integration tests"
"$REPO_ROOT/scripts/integration-test.sh"
info "power guard integration test (real assertions, isolated state)"
"$REPO_ROOT/scripts/power-guard-test.sh"
info "installer round-trip test (isolated HOME)"
"$REPO_ROOT/scripts/installer-roundtrip-test.sh"
if [[ "${CLAUDE_STATUS_SKIP_UPGRADE_TEST:-0}" != "1" ]]; then
  info "upgrade / rollback test (previous public release, isolated HOME)"
  "$REPO_ROOT/scripts/upgrade-rollback-test.sh"
fi
