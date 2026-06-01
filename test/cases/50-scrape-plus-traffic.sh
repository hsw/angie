#!/usr/bin/env bash
#
# Case 50: rlock TRAFFIC + rlock SCRAPE coexistence — the whole point of the
# patch.
#
# A background loop scrapes /status/ every ~50ms while SEVERAL parallel client
# workers flood / with a single known Host. The parallelism is genuine: the
# traffic is split across PAR=8 concurrent background curl loops (not one curl
# at a time), so the traffic path (branch 1 rlock on the host node) and the
# scrape path (the api walks the same shared rbtree under its own rlock) really
# do run at the same time across the 4 workers. Before the patch the traffic
# path took a WLOCK on every request, serialising against itself and the scrape;
# under the patch both sides hold only rlocks and coexist.
#
# NOTE: this case proves the two rlock paths COEXIST without errors under real
# client concurrency. It does NOT, and cannot over HTTP, prove which lock branch
# the code took — that branch selection is only observable via a uprobe on
# ngx_rwlock_wlock (the primary acceptance signal, run on Linux/prod), not here.
#
# Asserts:
#   (a) every scrape response is 200 (the api keeps serving JSON during traffic),
#   (b) every traffic response is 200 (the fast path keeps serving during scrape),
#   (c) the exact number of traffic requests sent all completed (total == FLOOD_N),
#   (d) the scrape actually ran a meaningful number of times (>= MIN_SCRAPES) so
#       "all 200" is not vacuous — fail closed otherwise.
#
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

HOST="host-coexist.example"
FLOOD_N=480             # total traffic requests
PAR=8                  # concurrent client workers (genuine client-side concurrency)
PER=$((FLOOD_N / PAR)) # requests per worker (480 / 8 = 60, divides evenly)
MIN_SCRAPES=5          # fail closed unless the scrape loop ran at least this many

scrape_codes="$(mktemp)"
traffic_dir="$(mktemp -d)"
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
    rm -rf "$scrape_codes" "$traffic_dir" "$stop_flag" "$stop_flag.done"
}
trap cleanup EXIT

# --- parallel foreground traffic flood ------------------------------------
# PAR background workers each fire PER requests concurrently, so the traffic
# path is genuinely concurrent with itself AND with the scrape loop.
traffic_worker() {
    local out="$1"
    local n
    for ((n = 0; n < PER; n++)); do
        curl -s -o /dev/null -w '%{http_code}\n' \
            -H "Host: ${HOST}" "$BASE_URL/" >> "$out"
    done
}

worker_pids=()
for ((w = 0; w < PAR; w++)); do
    traffic_worker "$traffic_dir/w${w}" &
    worker_pids+=("$!")
done
for pid in "${worker_pids[@]}"; do
    wait "$pid" 2>/dev/null || true
done

# stop the scrape loop and reap before tallying
: > "$stop_flag.done"
kill "$SCRAPE_PID" 2>/dev/null || true
wait "$SCRAPE_PID" 2>/dev/null || true

# --- tally ----------------------------------------------------------------
cat "$traffic_dir"/w* > "$traffic_dir/all" 2>/dev/null || true
t_total="$(wc -l < "$traffic_dir/all" | tr -d ' ')"
t_200="$(grep -c '^200$' "$traffic_dir/all" || true)"
s_total="$(wc -l < "$scrape_codes" | tr -d ' ')"
s_200="$(grep -c '^200$' "$scrape_codes" || true)"

printf 'traffic: %s/%s x200 (%s sent) ; scrape: %s/%s x200\n' \
    "$t_200" "$t_total" "$FLOOD_N" "$s_200" "$s_total"

# fail closed: the scrape loop must have run a meaningful number of times, else
# "all 200" is vacuous.
if [ "$s_total" -ge "$MIN_SCRAPES" ]; then
    pass "$(printf 'scrape loop ran %s times during flood (>= %s)' "$s_total" "$MIN_SCRAPES")"
else
    fail "$(printf 'scrape loop ran only %s times (< %s) — coexistence not exercised' "$s_total" "$MIN_SCRAPES")"
fi

# every traffic request sent must have completed (no dropped/lost requests).
if [ "$t_total" -eq "$FLOOD_N" ]; then
    pass "$(printf 'all %s traffic requests sent completed' "$FLOOD_N")"
else
    fail "$(printf 'traffic request count mismatch (%s completed, %s sent)' "$t_total" "$FLOOD_N")"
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
