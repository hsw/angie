#!/usr/bin/env bash
#
# Case 50: rlock TRAFFIC + rlock SCRAPE coexistence — the whole point of the
# patch.
#
# A background loop scrapes /status/ every ~50ms while the foreground floods /
# with a single known Host. Both the traffic path (branch 1 rlock on the host
# node) and the scrape path (the api walks the same shared rbtree under its own
# rlock) run concurrently across 4 workers. Before the patch the traffic path
# took a WLOCK on every request, serialising against itself and the scrape;
# under the patch both sides hold only rlocks and must coexist with no errors.
# Asserts:
#   (a) every scrape response is 200 (the api keeps serving JSON during traffic),
#   (b) every traffic response is 200 (the fast path keeps serving during scrape),
#   (c) the scrape actually ran (>0 scrapes) — fail closed otherwise.
#
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

HOST="host-coexist.example"
FLOOD_N=300

scrape_codes="$(mktemp)"
traffic_codes="$(mktemp)"
stop_flag="$(mktemp)"

# --- background scrape loop -----------------------------------------------
scrape_loop() {
    while [ ! -f "$stop_flag.done" ]; do
        curl -s -o /dev/null -w '%{http_code}\n' \
            "$BASE_URL/status/http/server_zones/" >> "$scrape_codes" 2>/dev/null || echo 000 >> "$scrape_codes"
        sleep 0.05
    done
}
scrape_loop &
SCRAPE_PID=$!

cleanup() {
    # signal the loop to stop, then reap it; never leave a stray curl loop.
    : > "$stop_flag.done"
    kill "$SCRAPE_PID" 2>/dev/null || true
    wait "$SCRAPE_PID" 2>/dev/null || true
    rm -f "$scrape_codes" "$traffic_codes" "$stop_flag" "$stop_flag.done"
}
trap cleanup EXIT

# --- foreground traffic flood ---------------------------------------------
for _ in $(seq 1 "$FLOOD_N"); do
    curl -s -o /dev/null -w '%{http_code}\n' \
        -H "Host: ${HOST}" "$BASE_URL/" >> "$traffic_codes"
done

# stop the scrape loop and reap before tallying
: > "$stop_flag.done"
kill "$SCRAPE_PID" 2>/dev/null || true
wait "$SCRAPE_PID" 2>/dev/null || true

# --- tally ----------------------------------------------------------------
t_total="$(wc -l < "$traffic_codes" | tr -d ' ')"
t_200="$(grep -c '^200$' "$traffic_codes" || true)"
s_total="$(wc -l < "$scrape_codes" | tr -d ' ')"
s_200="$(grep -c '^200$' "$scrape_codes" || true)"

printf 'traffic: %s/%s x200 ; scrape: %s/%s x200\n' "$t_200" "$t_total" "$s_200" "$s_total"

# fail closed: the scrape loop must actually have run, else "all 200" is vacuous
if [ "$s_total" -gt 0 ]; then
    pass "$(printf 'scrape loop ran (%s scrapes during flood)' "$s_total")"
else
    fail "scrape loop produced zero requests — coexistence not exercised"
fi

if [ "$t_200" -eq "$t_total" ] && [ "$t_total" -gt 0 ]; then
    pass "$(printf 'all %s traffic responses 200 during concurrent scrape' "$t_total")"
else
    fail "$(printf 'traffic not all 200 under scrape (%s/%s)' "$t_200" "$t_total")"
fi

if [ "$s_200" -eq "$s_total" ] && [ "$s_total" -gt 0 ]; then
    pass "$(printf 'all %s scrape responses 200 during concurrent flood' "$s_total")"
else
    fail "$(printf 'scrape not all 200 under flood (%s/%s)' "$s_200" "$s_total")"
fi

finish
