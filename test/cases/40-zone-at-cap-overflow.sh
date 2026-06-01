#!/usr/bin/env bash
#
# Case 40: zone-at-cap OVERFLOW (branch 2, lockless first_node).
#
# Sends requests across MORE distinct hosts than the zone can hold. The zone is
# `status_zone $host zone=perhost:50`, so it holds the "perhost" aggregate node
# PLUS up to 50 distinct host nodes. We flood OVERFLOW=70 distinct hosts back to
# back: the first 50 get their own zone (branches 3/1), and every host past the
# cap takes branch 2 — `stats_count >= count` returns first_node WITHOUT a lock,
# folding into the "perhost" aggregate. Asserts:
#   (a) no crash and EVERY response stays 200 across the overflow flood,
#   (b) the number of distinct per-host server zones never exceeds the cap (50),
#   (c) the server is still alive afterward (a fresh GET / -> 200).
#
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

CAP=50                  # max distinct host zones (matches zone=perhost:50)
OVERFLOW=70             # > CAP, forces branch 2 for the last ~20 hosts

codes_file="$(mktemp)"
trap 'rm -f "$codes_file"' EXIT

for i in $(seq 1 "$OVERFLOW"); do
    curl -s -o /dev/null -w '%{http_code}\n' \
        -H "Host: host-${i}.cap.example" "$BASE_URL/" >> "$codes_file"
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

# --- distinct host zones must not exceed the cap --------------------------
# Count how many of our host-N.cap.example keys made it into their own zone.
# Past the cap, branch 2 folds extra hosts into the "perhost" aggregate, so the
# count of OWN zones must be <= CAP.
json="$(curl -s "$BASE_URL/status/http/server_zones/" || true)"
own=0
for i in $(seq 1 "$OVERFLOW"); do
    if printf '%s' "$json" | json_zone_present "host-${i}.cap.example"; then
        own=$((own + 1))
    fi
done

printf 'status: %s distinct host zones materialised (cap=%s)\n' "$own" "$CAP"

if [ "$own" -le "$CAP" ]; then
    pass "$(printf 'distinct host zones (%s) did not exceed cap (%s) — branch 2 held' "$own" "$CAP")"
else
    fail "$(printf 'distinct host zones (%s) EXCEEDED cap (%s) — cap not enforced' "$own" "$CAP")"
fi

# The "perhost" aggregate node must exist (overflow hosts fold into it).
if printf '%s' "$json" | json_zone_present "perhost"; then
    pass "'perhost' aggregate zone present (overflow folded into first_node)"
else
    fail "'perhost' aggregate zone missing"
fi

# --- liveness: server still serving after the overflow --------------------
code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: liveness.cap.example' "$BASE_URL/" || echo 000)"
if [ "$code" = "200" ]; then
    pass "server alive after overflow (GET / -> 200)"
else
    fail "$(printf 'server not serving after overflow (GET / -> %s)' "$code")"
fi

finish
