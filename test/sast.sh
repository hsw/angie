#!/bin/bash
# sast.sh — host-side driver for the parallel SAST suite over the Angie rlock
# status_zone patch.
#
# 5 SAST tools (scan-build, clang-tidy, cppcheck, gcc-fanalyzer, flawfinder) run
# in parallel containers from the same image. Outputs land in tmp/sast-results/.
# Each tool gates only on findings inside the patched function
# ngx_http_get_stats_zone() (see test/docker/run-sast.sh).
#
# Valgrind/ASan are NOT part of this driver: their cases are HOST-driven over
# HTTP and run via their own drivers (bash test/valgrind.sh, test/asan.sh).
# `all` here runs the 5 SAST tools only (== `sast`).
#
# Usage:
#   bash test/sast.sh               # all 5 SAST tools in parallel, then summary
#   bash test/sast.sh sast          # alias for the above
#   bash test/sast.sh scan-build    # single tool
#   bash test/sast.sh clang-tidy
#   bash test/sast.sh cppcheck
#   bash test/sast.sh gcc-fanalyzer
#   bash test/sast.sh flawfinder
#   bash test/sast.sh summary       # re-print saved SAST summary

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

TOOL="${1:-all}"
case "$TOOL" in
    scan-build|clang-tidy|cppcheck|gcc-fanalyzer|flawfinder|all|sast|summary) ;;
    *)
        echo "sast.sh: unknown tool '${TOOL}'" >&2
        echo "  expected: scan-build | clang-tidy | cppcheck | gcc-fanalyzer | flawfinder | all | sast | summary" >&2
        echo "  (valgrind runs via 'bash test/valgrind.sh', asan via 'bash test/asan.sh')" >&2
        exit 2
        ;;
esac

COMPOSE_FILE="test/docker/docker-compose.sast.yml"
mkdir -p "${REPO_ROOT}/tmp/sast-results"

build_images() {
    local services=("$@")
    echo "==> building images for: ${services[*]}"
    docker compose -f "$COMPOSE_FILE" build "${services[@]}"
}

container_name() {
    case "$1" in
        scan-build|clang-tidy|cppcheck|gcc-fanalyzer|flawfinder|summary) echo "sast-$1" ;;
        *) echo "" ;;
    esac
}

# Run services in parallel and collect their exit codes after all finish.
run_parallel() {
    local services=("$@")
    docker compose -f "$COMPOSE_FILE" up "${services[@]}"
    local up_rc=$?
    local rc=0
    if [ "$up_rc" -ne 0 ]; then
        echo "run_parallel: 'docker compose up' exited $up_rc — failing closed" >&2
        rc=1
    fi
    echo
    echo "==> per-service exit codes"
    for s in "${services[@]}"; do
        local cname code
        cname="$(container_name "$s")"
        code="$(docker inspect --format '{{.State.ExitCode}}' "$cname" 2>/dev/null || echo "missing")"
        printf "  %-16s exit=%s\n" "$s" "$code"
        if [ "$code" != "0" ]; then
            rc=1
        fi
    done
    return $rc
}

rc=0
case "$TOOL" in
    all|sast)
        build_images scan-build clang-tidy cppcheck gcc-fanalyzer flawfinder
        echo "==> running 5 SAST tools in parallel (results -> tmp/sast-results/)"
        run_parallel scan-build clang-tidy cppcheck gcc-fanalyzer flawfinder
        rc=$?
        echo
        echo "==> SAST summary"
        docker compose -f "$COMPOSE_FILE" run --rm summary || true
        ;;
    summary)
        docker compose -f "$COMPOSE_FILE" run --rm summary
        rc=$?
        ;;
    *)
        build_images "$TOOL"
        echo "==> running single service: ${TOOL}"
        run_parallel "$TOOL"
        rc=$?
        ;;
esac

echo
echo "=== sast.sh summary ==="
echo "  tool:            ${TOOL}"
echo "  sast results:    ${REPO_ROOT}/tmp/sast-results/"
echo "  (asan:           run 'bash test/asan.sh'; valgrind: 'bash test/valgrind.sh')"
ls -la "${REPO_ROOT}/tmp/sast-results" 2>/dev/null | sed 's/^/    /' | head -15 || true

exit "$rc"
