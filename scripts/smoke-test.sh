#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 [bin_dir]" >&2
  exit 2
fi

BIN_DIR="${1:-$ROOT_DIR/dist/HanTask.app/Contents/MacOS}"
DAEMON_BIN="$BIN_DIR/hantaskd"
CLI_BIN="$BIN_DIR/hantask"

if [[ ! -x "$DAEMON_BIN" || ! -x "$CLI_BIN" ]]; then
  echo "Missing executable hantaskd or hantask in: $BIN_DIR" >&2
  exit 1
fi

# Keep the temporary home path short for macOS's 104-byte Unix socket limit.
HOME_DIR="/tmp/hantask-smoke.$$"
DAEMON_PID=""

cleanup() {
  if [[ -n "$DAEMON_PID" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$HOME_DIR"
}
trap cleanup EXIT

mkdir -p -m 700 "$HOME_DIR"
"$DAEMON_BIN" --home "$HOME_DIR" >"$HOME_DIR/daemon.stdout.log" 2>"$HOME_DIR/daemon.stderr.log" &
DAEMON_PID=$!

PING_OUT=""
for _ in $(seq 1 30); do
  if PING_OUT="$("$CLI_BIN" ping --home "$HOME_DIR" 2>/dev/null)"; then
    break
  fi
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    echo "hantaskd exited early during startup:" >&2
    cat "$HOME_DIR/daemon.stderr.log" >&2 || true
    exit 1
  fi
  sleep 0.1
done

if [[ "$PING_OUT" != "pong" ]]; then
  echo "Expected 'pong' from hantask ping, got: '$PING_OUT'" >&2
  cat "$HOME_DIR/daemon.stderr.log" >&2 || true
  exit 1
fi

if "$DAEMON_BIN" --home "$HOME_DIR" >/dev/null 2>&1; then
  echo "Expected second hantaskd instance to fail" >&2
  exit 1
fi
test "$("$CLI_BIN" ping --home "$HOME_DIR")" = "pong"

"$CLI_BIN" add smoke-hb --home "$HOME_DIR" --keep-alive --env DEMO=ok -- /bin/sh -c 'echo hello-smoke:$DEMO; sleep 30' >/dev/null

LIST_JSON="$("$CLI_BIN" list --home "$HOME_DIR" --json)"
grep -q '"smoke-hb"' <<<"$LIST_JSON"

HISTORY_JSON="$("$CLI_BIN" history smoke-hb --home "$HOME_DIR" --json)"
grep -q '"running"' <<<"$HISTORY_JSON"

LOG_OUT=""
for _ in $(seq 1 20); do
  LOG_OUT="$("$CLI_BIN" logs smoke-hb --home "$HOME_DIR" -n 20 2>/dev/null || true)"
  if grep -q 'hello-smoke:ok' <<<"$LOG_OUT"; then
    break
  fi
  sleep 0.1
done
grep -q 'hello-smoke:ok' <<<"$LOG_OUT"

PLIST_OUT="$("$CLI_BIN" agent-plist --home "$HOME_DIR")"
printf '%s' "$PLIST_OUT" | plutil -lint - >/dev/null
grep -q 'SuccessfulExit' <<<"$PLIST_OUT"
grep -q "$HOME_DIR" <<<"$PLIST_OUT"

"$CLI_BIN" daemon-stop --home "$HOME_DIR" >/dev/null
wait "$DAEMON_PID"
DAEMON_PID=""

echo "Smoke test passed: $BIN_DIR"
