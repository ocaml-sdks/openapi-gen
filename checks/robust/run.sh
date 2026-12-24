#!/bin/sh
# run.sh [PORT] VARIANT...: run the robustness checks against
# fault_server.py (on PORT and PORT+1), after `dune build` of the variants
# (native, native_default, native_cohttp, native_eio, native_async,
# native_async_default, native_navette: .exe;
# node: node.bc.js, run with node). Prints each output, and fails unless
# every variant has the outcome (ok or error) of
# checks/robust/outcomes.expected for each case.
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
for v in "$@"; do
  echo "== $v"
  case $v in
    node) node "$B/node.bc.js" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
    *) "$B/$v.exe" "http://127.0.0.1:$PORT" > "$TMP/$v.txt" ;;
  esac
  cat "$TMP/$v.txt"
  grep -q "timed out after 1s" "$TMP/$v.txt"
  test "$(grep -c 'ok, server saw' "$TMP/$v.txt")" -ge 6
  # A reset beyond max_retry_after: an error at once, saying when.
  awk '/^primary limit, reset in an hour/ { found = 1; ok = /resets at/; next }
       found == 1 { if (/^    retry/) ok = 0; found = 2 }
       END { exit !ok }' "$TMP/$v.txt"
  # A paced upload's failure comes back as an Error (a 401; with node's
  # fetch, a transport error, as without pacing), and frees its slot (the
  # next case).
  grep -Eq '^paced upload answered early \(401\) *error: (HTTP 401|transport error)' "$TMP/$v.txt"
  # A download whose request body is answered early: the HTTP error, not a
  # broken pipe (with node's fetch, either, as for an upload).
  case $v in
    node) re='(HTTP 401|transport error)' ;;
    *) re='HTTP 401' ;;
  esac
  grep -Eq "^download, body answered early \(401\) *error: $re" "$TMP/$v.txt"
  # Compressed bodies: asked for by libcurl and httpc (run) and fetch,
  # decoded. A
  # download asked for gzip gets the bytes as sent, but with fetch.
  case $v in
    native|native_default|native_eio|native_async|native_async_default|node)
      grep -Eq '^compressed body, run +ok, 100000 bytes, sent gzip' "$TMP/$v.txt" ;;
  esac
  case $v in
    node) grep -Eq '^compressed body, download +ok, decoded, sent gzip' "$TMP/$v.txt" ;;
    *) grep -Eq '^compressed body, download +ok, as sent, sent gzip' "$TMP/$v.txt" ;;
  esac
  # A redirect loop: an error at the limit, not retried.
  awk '/^redirect loop/ { found = 1; ok = /too many redirects/; next }
       found == 1 { if (/^    retry/) ok = 0; found = 2 }
       END { exit !ok }' "$TMP/$v.txt"
  # Redirects not followed: their own error, with the Location as sent
  # (with node's fetch, an upload's may be a transport error, as above).
  grep -Eq '^301, redirects off +error: HTTP 301, redirect to /creds/yes/[^ ]+ not followed' "$TMP/$v.txt"
  grep -Eq '^download, redirects off +error: HTTP 302, redirect to /x/[^ ]+ not followed' "$TMP/$v.txt"
  case $v in
    node) re='(HTTP 307, redirect to /echo/[^ ]+ not followed|transport error)' ;;
    *) re='HTTP 307, redirect to /echo/[^ ]+ not followed' ;;
  esac
  grep -Eq "^upload answered with a 307 +error: $re" "$TMP/$v.txt"
  grep -Eq '^run, redirect to file:// +error: HTTP 302, redirect to file://[^ ]+ not followed' "$TMP/$v.txt"
  # Each case's outcome (ok or error), without timings.
  grep -v '^ ' "$TMP/$v.txt" | sed -E 's/ (ok|error)(,|:) .*/ \1/; s/ +/ /g' > "$TMP/$v.outcomes"
  diff checks/robust/outcomes.expected "$TMP/$v.outcomes"
done
echo "expected outcomes: $*"
