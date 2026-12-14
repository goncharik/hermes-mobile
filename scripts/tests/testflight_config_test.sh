#!/usr/bin/env bash
#
# Checks where scripts/testflight.sh looks for its config. Each case runs a copy of the
# script in a throwaway repo root with a throwaway HOME, so the real config is never read.
# The configs leave ASC_APP empty: the script then stops at its variable check, before any
# network, git or build step, and the error names the config it actually loaded.
#
# Usage: scripts/tests/testflight_config_test.sh
set -uo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/testflight.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0

# run <case>: prepares $TMP/<case>/{repo,home} and runs the script there; output in $OUT.
setup() {
  ROOT="$TMP/$1/repo"; FAKE_HOME="$TMP/$1/home"
  mkdir -p "$ROOT/scripts" "$FAKE_HOME"
  cp "$SCRIPT" "$ROOT/scripts/testflight.sh"
}
run() { OUT="$(env -u TESTFLIGHT_ENV -u XDG_CONFIG_HOME HOME="$FAKE_HOME" "$@" \
  bash "$ROOT/scripts/testflight.sh" 2>&1)"; }
partial_config() { mkdir -p "$(dirname "$1")"; echo 'ASC_PROFILE_NAME="x"' >"$1"; }
expect() {
  if [[ "$OUT" == *"$2"* ]]; then echo "ok   $1"
  else echo "FAIL $1: expected '$2' in: $OUT"; failures=$((failures + 1)); fi
}

# A fresh clone (the CM deploy) has no scripts/testflight.local.env: the per-user config is used.
setup user-config
partial_config "$FAKE_HOME/.config/hermes-mobile/testflight.env"
run
expect "fresh clone reads ~/.config/hermes-mobile/testflight.env" \
  "ASC_APP is not set in $FAKE_HOME/.config/hermes-mobile/testflight.env"

setup xdg
partial_config "$TMP/xdg/xdg/hermes-mobile/testflight.env"
run XDG_CONFIG_HOME="$TMP/xdg/xdg"
expect "XDG_CONFIG_HOME is honoured" "ASC_APP is not set in $TMP/xdg/xdg/hermes-mobile/testflight.env"

setup local-wins
partial_config "$FAKE_HOME/.config/hermes-mobile/testflight.env"
partial_config "$ROOT/scripts/testflight.local.env"
run
expect "checkout config wins over the per-user one" "ASC_APP is not set in ./scripts/testflight.local.env"

setup env-wins
partial_config "$ROOT/scripts/testflight.local.env"
partial_config "$TMP/env-wins/explicit.env"
run TESTFLIGHT_ENV="$TMP/env-wins/explicit.env"
expect "TESTFLIGHT_ENV wins" "ASC_APP is not set in $TMP/env-wins/explicit.env"

setup none
run
expect "no config anywhere fails with both locations" \
  "No config at scripts/testflight.local.env or $FAKE_HOME/.config/hermes-mobile/testflight.env"

[ "$failures" -eq 0 ] && echo "All passed" || { echo "$failures failed"; exit 1; }
