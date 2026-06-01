#!/usr/bin/env bash
#
# bench-status-zone-rlock.sh
#
# Load/throughput benchmark for the rlock fast-path in
# ngx_http_get_stats_zone() (src/http/ngx_http_request.c).
#
# Purpose:
#   Drive `wrk` against a locally-built angie that is configured with a keyed
#   server status_zone ($host), and report req/s and p99 latency for three
#   scenarios that exercise the lock paths the patch touches:
#
#     test 1  known host        - single existing host -> pure rlock fast-path
#     test 2  zone fill / DDoS   - floods more distinct hosts than the zone
#                                  holds -> drives inserts up to the cap AND the
#                                  lockless cap-overflow branch (-> first_node)
#     test 3  scrape + traffic   - background /api/ scrape concurrent with load
#
#   Run it once against an unpatched build and once against a patched build
#   (passing a label) and diff the summaries to measure the effect.
#
#       ./bench-status-zone-rlock.sh unpatched
#       ./bench-status-zone-rlock.sh patched
#
# IMPORTANT - run on Linux:
#   This benchmark must be run on a Linux host to be representative of
#   production. The macOS build uses the Darwin src/os/unix/ngx_atomic.h
#   spinlock/atomics implementation, which differs from the Linux
#   implementation that production runs. Numbers from a macOS build are NOT
#   comparable to prod and must not be used as the acceptance signal.
#
#   The acceptance gate for the patch (per the plan) is an eBPF/perf uprobe on
#   ngx_rwlock_wlock dropping to ~0 for steady-state known-host traffic; that is
#   measured separately. This script measures throughput / latency, a secondary
#   metric, and confirms there is no regression.
#
# Environment variables (all optional):
#   BINARY     path to the angie binary       (default: <repo>/objs/angie)
#   PORT       listen port for the test server (default: 18080)
#   WORKERS    worker_processes                (default: 40)
#   ZONE_SIZE  status_zone host count (:N)     (default: 1000)
#   THREADS    wrk threads                     (default: 40)
#   CONNS      wrk connections                 (default: 1000)
#   DURATION   wrk per-test duration           (default: 30s)
#   FILL_HOSTS distinct hosts for test 2       (default: ZONE_SIZE + 500)
#              Must exceed the zone capacity (size + 1) so test 2 actually
#              crosses the cap and drives the lockless overflow branch.
#   RESULTS    file to append a results line   (default: none)
#
# Usage:
#   ./bench-status-zone-rlock.sh [label]
#
set -euo pipefail

###############################################################################
# Configuration
###############################################################################

LABEL="${1:-run}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
REPO_DIR="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"

BINARY="${BINARY:-${REPO_DIR}/objs/angie}"
PORT="${PORT:-18080}"
WORKERS="${WORKERS:-40}"
ZONE_SIZE="${ZONE_SIZE:-1000}"
THREADS="${THREADS:-40}"
CONNS="${CONNS:-1000}"
DURATION="${DURATION:-30s}"
# Test 2 floods more distinct hosts than the zone holds (capacity is
# ZONE_SIZE + 1) so it crosses the cap and exercises both the insert path and
# the lockless cap-overflow branch (-> first_node), not just the fill-to-cap.
FILL_HOSTS="${FILL_HOSTS:-$((ZONE_SIZE + 500))}"
RESULTS="${RESULTS:-}"

###############################################################################
# Prerequisite checks
###############################################################################

die() {
    echo "error: $*" >&2
    exit 1
}

note() {
    echo ">> $*"
}

check_prereqs() {
    # wrk
    if ! command -v wrk >/dev/null 2>&1; then
        echo "error: 'wrk' is not on PATH." >&2
        echo "       install it with one of:" >&2
        echo "         Debian/Ubuntu: sudo apt install wrk" >&2
        echo "         macOS (brew):  brew install wrk" >&2
        echo "         from source:   https://github.com/wg/wrk" >&2
        exit 1
    fi

    # curl (test 3 scrape loop)
    if ! command -v curl >/dev/null 2>&1; then
        die "'curl' is not on PATH (needed for the scrape scenario)."
    fi

    # angie binary
    [ -e "${BINARY}" ] || die "angie binary not found at '${BINARY}'. Build it first (./configure && make), or set BINARY=..."
    [ -x "${BINARY}" ] || die "angie binary '${BINARY}' is not executable."

    # Representativeness warning - this benchmark is only meaningful on Linux.
    local uname_s
    uname_s="$(uname -s)"
    if [ "${uname_s}" != "Linux" ]; then
        echo "WARNING: running on '${uname_s}', not Linux." >&2
        echo "         The ${uname_s} build is NOT representative of production." >&2
        echo "         Results here cannot be used as an acceptance signal." >&2
        echo "         (set BENCH_FORCE=1 to run anyway)" >&2
        if [ "${BENCH_FORCE:-0}" != "1" ]; then
            die "refusing to run a non-representative benchmark; set BENCH_FORCE=1 to override."
        fi
    fi
}

###############################################################################
# Temp prefix + config generation
###############################################################################

WORKDIR=""

cleanup() {
    # Stop angie if it is running, then remove the temp prefix.
    if [ -n "${WORKDIR}" ] && [ -f "${WORKDIR}/logs/nginx.pid" ]; then
        "${BINARY}" -p "${WORKDIR}" -c "${WORKDIR}/conf/angie.conf" -s stop >/dev/null 2>&1 || true
        # give the master a moment, then hard-kill any stragglers
        local pid
        pid="$(cat "${WORKDIR}/logs/nginx.pid" 2>/dev/null || true)"
        if [ -n "${pid}" ]; then
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                kill -0 "${pid}" 2>/dev/null || break
                sleep 0.3 2>/dev/null || true
            done
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    fi
    [ -n "${WORKDIR}" ] && rm -rf "${WORKDIR}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

make_prefix() {
    WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/bench-status-zone-rlock.XXXXXX")"
    mkdir -p "${WORKDIR}/conf" "${WORKDIR}/logs"

    # Keyed status_zone on $host. The ':N' suffix on the zone name is the host
    # capacity (see tests/api_http_status_zone.t, e.g. "zone=a_host:5").
    # location / { return 200; } is the load target; /api/ exposes the stats
    # API for the scrape scenario via the `api` directive.
    cat > "${WORKDIR}/conf/angie.conf" <<EOF
daemon off;
master_process on;
worker_processes ${WORKERS};
pid logs/nginx.pid;
error_log logs/error.log error;

events {
    worker_connections 16384;
}

http {
    access_log off;

    server {
        listen 127.0.0.1:${PORT} reuseport;

        status_zone \$host zone=bench:${ZONE_SIZE};

        location / {
            return 200;
        }

        location /api/ {
            api /;
        }
    }
}
EOF

    # Lua script for test 2: rotate the Host header across FILL_HOSTS distinct
    # names (host-0.example.com .. host-(FILL_HOSTS-1).example.com). FILL_HOSTS
    # exceeds the zone capacity (ZONE_SIZE + 1) so the rotation both fills the
    # zone to the cap and then overflows it, exercising the cap branch.
    cat > "${WORKDIR}/conf/rotate-host.lua" <<EOF
-- Rotating Host header to stress status_zone insert / cap branches.
local n = ${FILL_HOSTS}
local i = 0
request = function()
    local host = "host-" .. (i % n) .. ".example.com"
    i = i + 1
    return wrk.format("GET", "/", { ["Host"] = host })
end
EOF
}

###############################################################################
# Start / wait / stop angie
###############################################################################

start_angie() {
    note "starting angie (workers=${WORKERS}, port=${PORT}, prefix=${WORKDIR})"
    # Validate config first for a clear early failure.
    "${BINARY}" -t -p "${WORKDIR}" -c "${WORKDIR}/conf/angie.conf" \
        || die "angie config test failed (see above)."

    "${BINARY}" -p "${WORKDIR}" -c "${WORKDIR}/conf/angie.conf" &
    ANGIE_PID=$!

    # Wait for the listener to come up.
    local up=0
    for _ in $(seq 1 50); do
        if curl -fsS -o /dev/null -H "Host: example.com" "http://127.0.0.1:${PORT}/" 2>/dev/null; then
            up=1
            break
        fi
        # bail early if the master died
        kill -0 "${ANGIE_PID}" 2>/dev/null || die "angie exited during startup; check ${WORKDIR}/logs/error.log"
        sleep 0.2 2>/dev/null || true
    done
    [ "${up}" = "1" ] || die "angie did not become ready on port ${PORT}; check ${WORKDIR}/logs/error.log"
    note "angie is up"
}

###############################################################################
# wrk parsing helpers
###############################################################################
# Extract "Requests/sec:" and the p99 latency from a wrk run (with --latency
# the "Latency Distribution" block prints a "99%" line).

parse_rps() {
    # wrk prints e.g. "Requests/sec:  123456.78"
    awk '/Requests\/sec:/ { print $2 }' "$1" | tail -n1
}

parse_p99() {
    # With --latency, wrk prints a "Latency Distribution" section:
    #   99%    1.23ms
    awk '/Latency Distribution/ {indist=1; next}
         indist && /99%/ {print $2; exit}' "$1" | tail -n1
}

###############################################################################
# Scenarios
###############################################################################

RESULT_LINES=()

run_test1() {
    note "test 1: single known host (pure rlock fast-path)"
    local out="${WORKDIR}/wrk-test1.txt"
    wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
        -H "Host: example.com" \
        "http://127.0.0.1:${PORT}/" | tee "${out}"
    RESULT_LINES+=("test1 known-host    rps=$(parse_rps "${out}") p99=$(parse_p99 "${out}")")
}

run_test2() {
    note "test 2: ${FILL_HOSTS} distinct hosts vs zone cap ${ZONE_SIZE} (fill + overflow)"
    local out="${WORKDIR}/wrk-test2.txt"
    wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
        -s "${WORKDIR}/conf/rotate-host.lua" \
        "http://127.0.0.1:${PORT}/" | tee "${out}"
    RESULT_LINES+=("test2 zone-fill     rps=$(parse_rps "${out}") p99=$(parse_p99 "${out}")")
}

run_test3() {
    note "test 3: concurrent /api/ scrape + single-host traffic (coexistence)"
    local out="${WORKDIR}/wrk-test3.txt"
    local scrape_log="${WORKDIR}/scrape.log"
    local scrape_count_file="${WORKDIR}/scrape.count"
    echo 0 > "${scrape_count_file}"

    # Background scrape loop: hit the stats API ~every 100ms for the duration of
    # the wrk run. Stops when the stop-flag file appears.
    local stop_flag="${WORKDIR}/scrape.stop"
    rm -f "${stop_flag}"
    (
        c=0
        while [ ! -f "${stop_flag}" ]; do
            if curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/api/" 2>>"${scrape_log}"; then
                c=$((c + 1))
            fi
            sleep 0.1 2>/dev/null || true
        done
        echo "${c}" > "${scrape_count_file}"
    ) &
    local scrape_pid=$!

    wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
        -H "Host: example.com" \
        "http://127.0.0.1:${PORT}/" | tee "${out}"

    # Stop the scrape loop and collect its count.
    touch "${stop_flag}"
    wait "${scrape_pid}" 2>/dev/null || true
    local scrapes
    scrapes="$(cat "${scrape_count_file}" 2>/dev/null || echo '?')"
    note "test 3: ${scrapes} successful /api/ scrapes during load"
    RESULT_LINES+=("test3 scrape+traffic rps=$(parse_rps "${out}") p99=$(parse_p99 "${out}") scrapes=${scrapes}")
}

###############################################################################
# Main
###############################################################################

main() {
    check_prereqs
    make_prefix
    start_angie

    run_test1
    run_test2
    run_test3

    echo
    echo "==============================================================="
    echo " benchmark summary  (label: ${LABEL})"
    echo "   binary    : ${BINARY}"
    echo "   workers   : ${WORKERS}   port: ${PORT}   zone: bench:${ZONE_SIZE}"
    echo "   wrk       : -t${THREADS} -c${CONNS} -d${DURATION}"
    echo "   host/arch : $(uname -s)/$(uname -m)"
    echo "---------------------------------------------------------------"
    local line
    for line in "${RESULT_LINES[@]}"; do
        echo "   ${line}"
    done
    echo "==============================================================="

    if [ -n "${RESULTS}" ]; then
        {
            echo "# $(date '+%Y-%m-%d %H:%M:%S')  label=${LABEL}  $(uname -s)/$(uname -m)  -t${THREADS} -c${CONNS} -d${DURATION}"
            for line in "${RESULT_LINES[@]}"; do
                echo "${LABEL}  ${line}"
            done
        } >> "${RESULTS}"
        note "appended results to ${RESULTS}"
    fi
}

main "$@"
