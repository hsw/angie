#!/usr/bin/env bash
#
# Case 30: many-host INSERT (branch 3) + repeats (branch 1).
#
# Sends requests across M distinct Host headers where M is comfortably BELOW the
# zone cap (cap = 50 distinct hosts; M = 20). The first request for each host
# inserts its node under wlock (branch 3, with the double-check re-lookup); a
# second pass over the same M hosts hits the rlock fast path (branch 1).
# Asserts:
#   (a) every response is 200, and
#   (b) /status/ shows ALL M distinct per-host zones populated with the right
#       per-host request count (2 each: one insert pass + one repeat pass).
#
# Exported by run.sh: CONTAINER, BASE_URL, IMAGE.

set -uo pipefail

: "${BASE_URL:?BASE_URL must be set by run.sh}"

. "$(dirname "$0")/../lib/_caselib.sh"

M=20                    # < 50 cap, so all M get their own zone
PASSES=2                # insert pass + repeat (fast-path) pass

codes_file="$(mktemp)"
trap 'rm -f "$codes_file"' EXIT

for _ in $(seq 1 "$PASSES"); do
    for i in $(seq 1 "$M"); do
        curl -s -o /dev/null -w '%{http_code}\n' \
            -H "Host: host-${i}.insert.example" "$BASE_URL/" >> "$codes_file"
    done
done

total="$(wc -l < "$codes_file" | tr -d ' ')"
n200="$(grep -c '^200$' "$codes_file" || true)"
expect=$((M * PASSES))

printf 'inserted %s hosts x %s passes -> %s/%s x200\n' "$M" "$PASSES" "$n200" "$total"

if [ "$n200" -eq "$expect" ]; then
    pass "$(printf 'every request was 200 (%s/%s)' "$n200" "$expect")"
else
    fail "$(printf 'not all requests were 200 (%s/%s)' "$n200" "$expect")"
fi

# --- scrape: all M host zones present, each with total == PASSES -----------
json="$(curl -s "$BASE_URL/status/http/server_zones/" || true)"

present=0
right_count=0
for i in $(seq 1 "$M"); do
    host="host-${i}.insert.example"
    if printf '%s' "$json" | json_zone_present "$host"; then
        present=$((present + 1))
        got="$(printf '%s' "$json" | json_zone_requests "$host")"
        if [ "${got:-0}" -eq "$PASSES" ]; then
            right_count=$((right_count + 1))
        fi
    fi
done

printf 'status: %s/%s host zones present, %s/%s with requests.total==%s\n' \
    "$present" "$M" "$right_count" "$M" "$PASSES"

if [ "$present" -eq "$M" ]; then
    pass "$(printf 'all %s distinct host zones populated (branch 3 insert)' "$M")"
else
    fail "$(printf 'only %s/%s host zones present' "$present" "$M")"
    printf 'server_zones JSON (head): %s\n' "$(printf '%s' "$json" | head -c 400)"
fi

if [ "$right_count" -eq "$M" ]; then
    pass "$(printf 'every host zone counted %s requests (insert + fast-path repeat)' "$PASSES")"
else
    fail "$(printf 'only %s/%s host zones had requests.total==%s' "$right_count" "$M" "$PASSES")"
fi

finish
