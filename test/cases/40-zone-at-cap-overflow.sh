#!/usr/bin/env bash
#
# Case 40: zone-at-cap OVERFLOW (branch 2, lockless first_node).
#
# Drives a DEDICATED small zone reached only by this case: the `*.cap.test`
# server runs `status_zone $host zone=capzone:5`, so it holds the "capzone"
# zone-name aggregate node (first_node) PLUS up to CAP=5 distinct host nodes
# (internally count = 5 + 1; see ngx_http_core_status_zone()). Because no other
# case touches this zone, its fill is deterministic.
#
# We flood OVERFLOW=30 distinct hosts (host-1.cap.test .. host-30.cap.test),
# each exactly once. The first 5 distinct hosts insert their own zone (branches
# 3/1); every host past the cap takes branch 2 — `stats_count >= count` returns
# first_node WITHOUT a lock — folding into the "capzone" aggregate. Asserts:
#   (a) no crash and EVERY response stays 200 across the overflow flood,
#   (b) the zone fills to EXACTLY the cap — distinct per-host zones == CAP (this
#       positively proves the zone actually reached its cap so branch 2 fired,
#       not merely "<= CAP" which passes even when the cap is never reached),
#   (c) the "capzone" aggregate (first_node) absorbed the overflow: its
#       requests.total == OVERFLOW - CAP (every over-cap host folded onto it),
#   (d) the server is still alive afterward (a fresh GET / -> 200).
#
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

CAP=5                    # distinct host zones the zone can hold (matches capzone:5)
OVERFLOW=30             # >> CAP, guarantees the cap is reached and branch 2 fires
OVERFLOW_REQS=$((OVERFLOW - CAP))   # requests expected to fold onto first_node

codes_file="$(mktemp)"
trap 'rm -f "$codes_file"' EXIT

for i in $(seq 1 "$OVERFLOW"); do
    curl -s -o /dev/null -w '%{http_code}\n' \
        -H "Host: host-${i}.cap.test" "$BASE_URL/" >> "$codes_file"
done

total="$(wc -l < "$codes_file" | tr -d ' ')"
n200="$(grep -c '^200$' "$codes_file" || true)"
n5xx="$(grep -cE '^5[0-9][0-9]$' "$codes_file" || true)"

printf 'overflow flood: %s distinct hosts -> %s x200, %s x5xx\n' "$total" "$n200" "$n5xx"

if [ "$n5xx" -ne 0 ]; then
    fail "$(printf 'overflow produced %s x5xx (cap path must not error)' "$n5xx")"
else
    pass "overflow flood produced zero 5xx (no crash on cap)"
fi

if [ "$n200" -eq "$OVERFLOW" ]; then
    pass "$(printf 'every overflow response was 200 (%s/%s)' "$n200" "$OVERFLOW")"
else
    fail "$(printf 'not all overflow responses were 200 (%s/%s)' "$n200" "$OVERFLOW")"
fi

# --- the zone must fill to EXACTLY the cap ---------------------------------
# Count how many host-N.cap.test keys got their own zone. With OVERFLOW >> CAP
# and a dedicated zone, this must equal CAP exactly: anything less means the cap
# was never reached (branch 2 never fired — a vacuous test); anything more means
# the cap was not enforced.
json="$(curl -s "$BASE_URL/status/http/server_zones/" || true)"
own=0
for i in $(seq 1 "$OVERFLOW"); do
    if printf '%s' "$json" | json_zone_present "host-${i}.cap.test"; then
        own=$((own + 1))
    fi
done

printf 'status: %s distinct host zones materialised (cap=%s)\n' "$own" "$CAP"

if [ "$own" -eq "$CAP" ]; then
    pass "$(printf 'distinct host zones == cap (%s) — zone fully filled, branch 2 fired' "$own")"
else
    fail "$(printf 'distinct host zones (%s) != cap (%s) — cap not reached/enforced' "$own" "$CAP")"
fi

# --- the aggregate (first_node) must have absorbed the overflow -----------
# Every host past the cap routed to first_node, the "capzone" zone-name
# aggregate. Its requests.total must equal the number of over-cap requests.
# THIS is what proves overflow actually routed to first_node (branch 2), not
# just that distinct zones were capped.
agg="$(printf '%s' "$json" | json_zone_requests "capzone")"
agg="${agg:-MISSING}"

printf 'status: capzone aggregate requests.total = %s (expected %s)\n' "$agg" "$OVERFLOW_REQS"

if [ "$agg" = "$OVERFLOW_REQS" ]; then
    pass "$(printf 'capzone aggregate absorbed overflow (requests.total == %s)' "$OVERFLOW_REQS")"
else
    fail "$(printf 'capzone aggregate did not absorb overflow (total=%s, expected %s)' "$agg" "$OVERFLOW_REQS")"
fi

# --- liveness: server still serving after the overflow --------------------
code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: liveness.cap.test' "$BASE_URL/" || echo 000)"
if [ "$code" = "200" ]; then
    pass "server alive after overflow (GET / -> 200)"
else
    fail "$(printf 'server not serving after overflow (GET / -> %s)' "$code")"
fi

finish
