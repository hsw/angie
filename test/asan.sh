#!/usr/bin/env bash
#
# asan.sh — host-side driver for the AddressSanitizer + UBSan variant of the
# Angie rlock status_zone fast-path build.
#
# Builds the instrumented image (test/docker/Dockerfile.asan) if missing, boots
# a container serving OUR test config on a host port, runs the full case set
# test/cases/*.sh against it over HTTP (the same cases test/run.sh uses — NOT
# rewritten), then cats the per-pid sanitizer log files out of the container
# and gates on them.
#
# Usage:
#   bash test/asan.sh
# Env:
#   AZ_ASAN_CASES   space-separated case-number prefixes to run (default below)
#   HOST_PORT       host port to bind (default 18091 — avoids run.sh's 18080)
#
# Gate:
#   * ANY `==ERROR: AddressSanitizer` -> hard fail.
#   * UBSan `runtime error:` lines -> fail, EXCEPT known Angie/nginx-CORE noise:
#       - the function-pointer-cast class (fires for every module via core's
#         generic handler casts);
#       - any finding whose source location is core src/ (core, http, event, os)
#         OTHER than the two files this patch touches. A runtime error in
#         ngx_http_request.c (home of ngx_http_get_stats_zone, the patched
#         function) OR ngx_http_core_module.c (home of stats_count / first_node /
#         the status_zone init the patch interacts with) is treated as REAL.
#   * Fails closed if zero HTTP traffic succeeded.
#
# All four cases drive the patched path: single-host fast path (20), multi-host
# insert (30), cap overflow (40), and scrape+traffic coexistence (50).
#
# Logs land in tmp/asan-logs/ on the host (gitignored).

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

IMAGE="angie-status-zone-asan:latest"
CONTAINER="angie-status-zone-asan-$$"
HOST_PORT="${HOST_PORT:-18091}"
BASE_URL="http://127.0.0.1:${HOST_PORT}"
LOG_DIR="${REPO_ROOT}/tmp/asan-logs"

AZ_ASAN_CASES="${AZ_ASAN_CASES:-20 30 40 50}"

mkdir -p "$LOG_DIR"

PASS=0
FAIL=0
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad()  { printf '\033[1;31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }

cleanup() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# --- build ----------------------------------------------------------------
# ALWAYS rebuild: the source under test changes between runs, so reusing an
# existing :latest would validate a STALE binary and report a false green. The
# docker layer cache makes this near-instant when nothing changed, and correctly
# picks up source/config edits when something did.
log "building ${IMAGE} from test/docker/Dockerfile.asan"
docker build -t "$IMAGE" -f test/docker/Dockerfile.asan . || {
    echo "asan.sh: docker build failed" >&2; exit 1; }

# --- boot + serve ---------------------------------------------------------
cleanup
log "booting container ${CONTAINER} on :${HOST_PORT}"
docker run -d --name "$CONTAINER" -p "${HOST_PORT}:80" "$IMAGE" >/dev/null || {
    echo "asan.sh: docker run failed" >&2; exit 1; }

# ASan startup is slower than the plain build; allow generous retries.
ready=0
for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null "$BASE_URL/" 2>/dev/null; then
        ready=1; break
    fi
    sleep 0.5
done
if [ "$ready" -eq 1 ]; then
    ok "instrumented server is up"
else
    bad "server did not come up"
    docker logs "$CONTAINER" 2>&1 | tail -40 || true
    exit 1
fi

# --- run case subset ------------------------------------------------------
export CONTAINER BASE_URL IMAGE
traffic_ok=0
for n in $AZ_ASAN_CASES; do
    shopt -s nullglob
    matches=(test/cases/"${n}"-*.sh)
    shopt -u nullglob
    if [ "${#matches[@]}" -eq 0 ]; then
        bad "no case file matches prefix '${n}'"
        continue
    fi
    for case_file in "${matches[@]}"; do
        log "case: $case_file"
        if bash "$case_file"; then
            ok "case $(basename "$case_file")"
            traffic_ok=1
        else
            bad "case $(basename "$case_file")"
            # a case failing is itself a signal, but a sanitizer finding may be
            # the cause — keep going and let the log scan decide the gate.
            traffic_ok=1
        fi
    done
done

# --- collect sanitizer logs ----------------------------------------------
# ASan/UBSan write each finding to its per-pid file under /tmp/sanlog at the
# MOMENT it occurs, so the files already hold everything. We cat them out NOW,
# while the container is still running. We deliberately do NOT `angie -s quit`
# first: the foreground master is PID 1, so quitting stops the container and the
# subsequent docker exec cat would return nothing — false green.
SAN_OUT="${LOG_DIR}/sanitizer.txt"
docker exec "$CONTAINER" sh -c 'cat /tmp/sanlog/* 2>/dev/null' > "$SAN_OUT" 2>/dev/null || true

if [ "$traffic_ok" -eq 0 ]; then
    bad "no case produced successful traffic — instrumented angie may not have served; failing closed"
fi

# --- scan for findings ----------------------------------------------------
echo
log "=== sanitizer findings ==="
found_real=0

asan_hits="$(grep -E '==ERROR: AddressSanitizer' "$SAN_OUT" 2>/dev/null || true)"
if [ -n "$asan_hits" ]; then
    echo "--- AddressSanitizer ERROR(s) ---"
    grep -E '==ERROR: AddressSanitizer|SUMMARY: AddressSanitizer' "$SAN_OUT" | head -20
    found_real=1
fi

# UBSan: a `runtime error:` line carries its COMPILE-TIME source location, so we
# classify by that path:
#   * the function-pointer-cast class fires from core's generic handler casts
#     for EVERY module — pure core noise;
#   * any runtime error anchored in core src (core/event/os, OR http/ EXCEPT the
#     two patched-interacting files) is core noise;
#   * a runtime error in ngx_http_request.c (the patched function) OR
#     ngx_http_core_module.c (stats_count / first_node / status_zone init the
#     patch interacts with) is a REAL finding.
ubsan_real="$(grep -E 'runtime error:' "$SAN_OUT" 2>/dev/null \
    | grep -v 'call to function .* through pointer to incorrect function type' \
    | grep -vE '(^|[[:space:]/])src/(core|event|os)/' \
    | grep -vE '(^|[[:space:]/])src/http/(modules/|v2/)?[a-z0-9_]*\.c' \
    || true)"
# Re-include any finding in the two files the broad http filter above removed
# but that we treat as REAL: ngx_http_request.c and ngx_http_core_module.c.
ubsan_req="$(grep -E 'runtime error:' "$SAN_OUT" 2>/dev/null \
    | grep -E '(ngx_http_request|ngx_http_core_module)\.c:' || true)"
ubsan_real="$(printf '%s\n%s\n' "$ubsan_real" "$ubsan_req" | grep -E 'runtime error:' | sort -u || true)"
ubsan_noise="$(grep -cE 'runtime error:' "$SAN_OUT" 2>/dev/null || true)"

if [ -n "$ubsan_real" ]; then
    echo "--- UBSan runtime error(s) in the patched core file(s) ---"
    printf '%s\n' "$ubsan_real" | head -20
    found_real=1
fi
if [ "${ubsan_noise:-0}" -gt 0 ] && [ -z "$ubsan_real" ]; then
    echo "  (filtered ${ubsan_noise} core UBSan noise line(s) — see ${SAN_OUT})"
fi

if [ "$found_real" -eq 0 ] && [ -z "$asan_hits" ]; then
    echo "  no sanitizer findings in the patched path"
fi

echo
log "=== asan summary: $PASS passed, $FAIL failed ==="
echo "  case subset:     ${AZ_ASAN_CASES}"
echo "  log dir:         ${LOG_DIR}/"
echo "  sanitizer log:   ${SAN_OUT}"

if [ "$FAIL" -ne 0 ] || [ "$found_real" -ne 0 ]; then
    exit 1
fi
exit 0
