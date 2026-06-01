#!/usr/bin/env bash
#
# Case 20: single-host rlock FAST PATH (branch 1).
#
# Floods N requests with ONE Host header. The very first request inserts the
# host node (branch 3, wlock); every subsequent request finds it already in the
# rbtree and takes the rlock fast path (rlock -> lookup -> unlock -> return) —
# the exact path the patch optimised. Asserts:
#   (a) EVERY response is 200 (no 5xx — the fast path serves correctly), and
#   (b) /status/http/server_zones/<host> reports a requests.total reflecting the
#       flood (proving the per-host counter was updated under the rlock path).
#
# Drives the already-running container booted by run.sh.
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

HOST="host-fastpath.example"
FLOOD_N=200

codes_file="$(mktemp)"
trap 'rm -f "$codes_file"' EXIT

for _ in $(seq 1 "$FLOOD_N"); do
    curl -s -o /dev/null -w '%{http_code}\n' \
        -H "Host: ${HOST}" "$BASE_URL/" >> "$codes_file"
done

total="$(wc -l < "$codes_file" | tr -d ' ')"
n200="$(grep -c '^200$' "$codes_file" || true)"
n5xx="$(grep -cE '^5[0-9][0-9]$' "$codes_file" || true)"

printf 'flood: %s requests -> %s x200, %s x5xx\n' "$total" "$n200" "$n5xx"

if [ "$total" -ne "$FLOOD_N" ]; then
    fail "$(printf 'sent %s but recorded %s responses' "$FLOOD_N" "$total")"
fi

if [ "$n5xx" -ne 0 ]; then
    fail "$(printf 'flood produced %s x5xx (fast path must serve cleanly)' "$n5xx")"
else
    pass "flood produced zero 5xx"
fi

if [ "$n200" -eq "$total" ] && [ "$total" -gt 0 ]; then
    pass "$(printf 'every flooded response was 200 (%s/%s)' "$n200" "$total")"
else
    fail "$(printf 'not all flooded responses were 200 (%s/%s)' "$n200" "$total")"
fi

# --- scrape: the host's per-zone counter must reflect the flood ------------
# The status_zone counts the request that hit the location it covers (GET /).
# requests.total for this host must be >= FLOOD_N (it may be slightly higher if
# an earlier case already touched this exact host — it doesn't, names are
# unique per case — so == FLOOD_N is expected, but we assert >= to be robust).
json="$(curl -s "$BASE_URL/status/http/server_zones/" || true)"
got="$(printf '%s' "$json" | json_zone_requests "$HOST")"

if [ -z "$got" ]; then
    fail "host zone '${HOST}' not present in /status/ server_zones"
    printf 'server_zones JSON (head): %s\n' "$(printf '%s' "$json" | head -c 400)"
elif [ "$got" -ge "$FLOOD_N" ]; then
    pass "$(printf "status: host '%s' requests.total=%s (>= %s flood)" "$HOST" "$got" "$FLOOD_N")"
else
    fail "$(printf "status: host '%s' requests.total=%s (< %s flood)" "$HOST" "$got" "$FLOOD_N")"
fi

finish
