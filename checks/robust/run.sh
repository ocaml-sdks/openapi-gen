#!/bin/sh
# run.sh [PORT] VARIANT...: run the robustness checks against
# fault_server.py, after `dune build` of the variants (native, native_cohttp,
# native_eio, native_async: .exe; node: node.bc.js, run with node). Prints
# each output, and fails unless every variant has the same outcome (ok or
# error) for each case as the first one.
set -eu
cd "$(dirname "$0")/../.."
PORT=8787
case "${1:-}" in [0-9]*) PORT=$1; shift ;; esac
B=_build/default/checks/robust
TMP=$(mktemp -d)
python3 checks/robust/fault_server.py "$PORT" > "$TMP/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$TMP"' EXIT INT TERM
sleep 1
first=""
for v in "$@"; do
  echo "== $v"
  case $v in
    node) node "$B/node.bc.js" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
    *) "$B/$v.exe" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
  esac
  cat "$TMP/$v.txt"
  grep -q "timed out after 1s" "$TMP/$v.txt"
  test "$(grep -c 'ok, server saw' "$TMP/$v.txt")" -ge 6
  # Each case's outcome (ok or error), without timings.
  grep -v '^ ' "$TMP/$v.txt" | sed -E 's/^(.{34}) (ok|error)[^ ]*.*/\1 \2/' > "$TMP/$v.outcomes"
  if [ -z "$first" ]; then first=$v; else diff "$TMP/$first.outcomes" "$TMP/$v.outcomes"; fi
done
echo "same outcomes: $*"
