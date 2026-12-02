#!/bin/sh
# run.sh [PORT] VARIANT...: run the GraphQL checks against server.py (on
# PORT, default 8805), after `dune build` of the variants (native,
# native_cohttp, native_eio, native_async: .exe; node: node.bc.js, run with
# node). Prints each output, and fails unless every variant has the
# outcomes of checks/graphql/outcomes.expected.
set -eu
cd "$(dirname "$0")/../.."
PORT=8805
case "${1:-}" in [0-9]*) PORT=$1; shift ;; esac
B=_build/default/checks/graphql
TMP=$(mktemp -d)
python3 checks/graphql/server.py "$PORT" > "$TMP/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$TMP"' EXIT INT TERM
sleep 1
for v in "$@"; do
  echo "== $v"
  case $v in
    node) node "$B/node.bc.js" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
    *) "$B/$v.exe" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
  esac
  cat "$TMP/$v.txt"
  diff checks/graphql/outcomes.expected "$TMP/$v.txt"
done
echo "expected outcomes: $*"
