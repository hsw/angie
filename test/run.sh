#!/usr/bin/env bash
#
# Integration test harness for the Angie rlock status_zone fast-path patch.
#
# Builds ANGIE itself from the local patched source (test/Dockerfile) inside
# Docker, boots it with the test config, and asserts:
#   - the installed `angie` binary exists (build produced objs/angie + install)
#   - `angie -t` passes (config valid)
#   - GET / returns 200
#
# Then runs every test/cases/*.sh against the running container. Each case is a
# HOST-driven HTTP test sourced with helper env exported (CONTAINER, BASE_URL).
#
# Usage: bash test/run.sh
# Env:   HOST_PORT  host port to bind (default 18080)

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

IMAGE="angie-status-zone-test"
CONTAINER="angie-status-zone-test-$$"
HOST_PORT="${HOST_PORT:-18080}"
BASE_URL="http://127.0.0.1:${HOST_PORT}"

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
log "building image $IMAGE from test/Dockerfile (Angie full-source build)"
if ! docker build -t "$IMAGE" -f test/Dockerfile .; then
    echo "run.sh: docker build failed" >&2
    exit 1
fi

# --- binary built & installed --------------------------------------------
log "checking the angie binary was built and installed"
if docker run --rm "$IMAGE" test -x /usr/sbin/angie; then
    ok "/usr/sbin/angie installed"
else
    bad "angie binary missing"
fi

# --- config validates -----------------------------------------------------
log "checking 'angie -t' (config valid)"
docker run --rm "$IMAGE" angie -t >/tmp/angie-t.out 2>&1 || true
if grep -q "syntax is ok" /tmp/angie-t.out; then
    ok "angie -t: syntax is ok"
else
    bad "angie -t: syntax check failed"
    cat /tmp/angie-t.out || true
fi
if grep -q "test is successful" /tmp/angie-t.out; then
    ok "angie -t: test is successful"
else
    bad "angie -t: config test not successful"
    cat /tmp/angie-t.out || true
fi

# --- boot + serve ---------------------------------------------------------
cleanup
log "booting container on :$HOST_PORT"
docker run -d --name "$CONTAINER" -p "${HOST_PORT}:80" "$IMAGE" >/dev/null || {
    echo "run.sh: docker run failed" >&2; exit 1; }

# wait for the server to accept connections
ready=0
for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null "$BASE_URL/" 2>/dev/null; then
        ready=1
        break
    fi
    sleep 0.5
done
if [ "$ready" -eq 1 ]; then
    ok "server is up"
else
    bad "server did not come up"
    docker logs "$CONTAINER" 2>&1 | tail -40 || true
    exit 1
fi

log "checking GET / returns 200"
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/" || echo 000)"
if [ "$code" = "200" ]; then
    ok "GET / -> 200"
else
    bad "GET / -> $code (expected 200)"
fi

# --- run case files -------------------------------------------------------
export CONTAINER BASE_URL IMAGE
shopt -s nullglob
for case_file in test/cases/*.sh; do
    log "case: $case_file"
    if bash "$case_file"; then
        ok "case $(basename "$case_file")"
    else
        bad "case $(basename "$case_file")"
    fi
done
shopt -u nullglob

# --- summary --------------------------------------------------------------
echo
log "summary: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
