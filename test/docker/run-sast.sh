#!/bin/bash
# run-sast.sh — in-container SAST dispatcher for the Angie rlock status_zone
# fast-path patch.
#
# Runs one of:
#   scan-build | clang-tidy | cppcheck | gcc-fanalyzer | flawfinder | all | summary
#
# Each tool writes raw output to /work/sast-results/<tool>.log (mounted from the
# host as tmp/sast-results/). The host driver `test/sast.sh` is the convenient
# entry point; this script is only invoked inside the SAST image.
#
# ANALYSIS TARGET: the single CORE file we patched,
#   /work/angie/src/http/ngx_http_request.c
# specifically the function ngx_http_get_stats_zone().
#
# SCOPING — THE KEY DIFFERENCE FROM A MODULE HARNESS:
#   ngx_http_request.c is 4900+ lines of Angie/nginx CORE that we did NOT write.
#   We therefore CANNOT gate on the whole file being clean. Instead we compute
#   the start/end line of ngx_http_get_stats_zone() at runtime and gate ONLY on
#   findings that fall inside that range (or name the function). Every other
#   finding in the file is ADVISORY — printed, never blocking.
#
# Gate policy (within the function range only):
#   Blocking: clang-tidy, cppcheck, gcc-fanalyzer, flawfinder
#   Advisory: scan-build (logged, never gates)

set -uo pipefail

overall_rc=0

TOOL="${1:-all}"
RESULTS=/work/sast-results
mkdir -p "$RESULTS"

NGINX_SRC=/work/angie
TARGET_FILE="${NGINX_SRC}/src/http/ngx_http_request.c"
FUNC="ngx_http_get_stats_zone"

# Include paths to parse the core file outside compile_commands (cppcheck).
NGINX_INCS=(
  -I"${NGINX_SRC}/src/core"
  -I"${NGINX_SRC}/src/event"
  -I"${NGINX_SRC}/src/event/modules"
  -I"${NGINX_SRC}/src/os/unix"
  -I"${NGINX_SRC}/src/http"
  -I"${NGINX_SRC}/src/http/modules"
  -I"${NGINX_SRC}/src/http/v2"
  -I"${NGINX_SRC}/objs"
)

# --- compute the line range of ngx_http_get_stats_zone() ------------------
# The definition is `<return type>\n<FUNC>(args...)`. We find the line where
# FUNC( starts a line, back up 1 for the return-type line, then scan forward to
# the first `}` at column 0 (the function close). Both numbers are printed.
compute_func_range() {
    awk -v fn="$FUNC" '
        # signature: a line that begins with "<fn>("
        $0 ~ "^" fn "\\(" {
            start = NR - 1          # return-type line directly above
            infunc = 1
            next
        }
        infunc && /^}/ {
            print start, NR
            exit
        }
    ' "$TARGET_FILE"
}

read -r FUNC_START FUNC_END < <(compute_func_range)
if [ -z "${FUNC_START:-}" ] || [ -z "${FUNC_END:-}" ]; then
    echo "run-sast.sh: FATAL — could not locate ${FUNC}() in ${TARGET_FILE}" >&2
    echo "  (the patch may have moved/renamed it; refusing to run with no gate scope)" >&2
    exit 3
fi
echo "scoped gate: ${FUNC}() spans lines ${FUNC_START}-${FUNC_END} of ${TARGET_FILE}"

# in_scope <logfile> : print the findings from <logfile> that reference
# ngx_http_request.c at a line within [FUNC_START, FUNC_END], OR mention the
# function name. Used by every blocking gate. Matches the common
# "<path>:<line>:" finding format; the line number is field 2 after the path.
in_scope() {
    local logf="$1"
    [ -f "$logf" ] || return 0
    awk -v fn="$FUNC" -v lo="$FUNC_START" -v hi="$FUNC_END" '
        # explicit function-name mention is always in scope
        index($0, fn) > 0 { print; next }
        # path:line: ... — match ngx_http_request.c with a line number in range
        /ngx_http_request\.c:[0-9]+:/ {
            line = $0
            sub(/.*ngx_http_request\.c:/, "", line)
            sub(/:.*/, "", line)
            n = line + 0
            if (n >= lo && n <= hi) { print }
        }
    ' "$logf"
}

# tee_failed <tool> <tee_rc> : the analyzer pipeline is `tool ... | tee <log>`.
# Each analyzer log is truncated immediately BEFORE its pipeline (`: > <log>`),
# so the log only ever holds THIS run's output — staleness can never produce a
# false green. The "did the log get written" signal is `tee`'s exit status
# (PIPESTATUS[1]), NOT log emptiness: a clean silent run (e.g. clang-tidy with no
# diagnostics) legitimately writes a zero-byte log, so emptiness is not failure.
# A non-zero tee_rc means the log could not be written (e.g. $RESULTS unwritable
# or full) → the gate cannot trust its analysis. Fail CLOSED: set overall_rc=1
# and return 0 (success) == "yes, tee failed, caller should bail" so that
# `if tee_failed <tool> <rc>; then return; fi` skips the (untrustworthy) scoped
# gate. When tee_rc is 0 (log written), return non-zero == "tee ok, carry on".
tee_failed() {
    local tool="$1" tee_rc="$2"
    if [ "$tee_rc" -ne 0 ]; then
        echo "BLOCKING: could not write ${tool} log — tee failed (rc=${tee_rc}); failing closed" >&2
        overall_rc=1
        return 0
    fi
    return 1
}

configure_nginx() {
    local cc="$1"
    local extra_cflags="${2:-}"
    local rc
    cd "$NGINX_SRC"
    make clean 2>/dev/null || true
    ./configure \
      --with-cc="$cc" \
      --with-cc-opt="-Wno-error ${extra_cflags}" \
      --with-http_v2_module \
      --with-http_ssl_module \
      --with-pcre \
      2>&1 | tail -3
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        echo "configure_nginx: ./configure failed (rc=${rc}) for cc=${cc}" >&2
        return "$rc"
    fi
    return 0
}

run_scan_build() {
    echo "=== scan-build ==="
    if ! configure_nginx clang; then
        echo "blocking: configure failed for scan-build — skipping analyzer" >&2
        overall_rc=1
        return
    fi
    # ADVISORY: --status-bugs makes scan-build exit non-zero on any finding. We
    # log the rc but never OR it into overall_rc (and scan-build findings span
    # the whole core tree, far outside our function).
    # NOTE: declare locals BEFORE the pipeline; snapshot the WHOLE PIPESTATUS in
    # ONE statement before indexing. A scalar `rc=${PIPESTATUS[0]}` resets
    # PIPESTATUS, so reading [1] afterwards would lose tee's real status. See the
    # run_clang_tidy comment for the full rationale.
    local rc tee_rc ps
    : > "$RESULTS/scan-build.log"
    CCC_CC=clang CCC_CXX=clang++ \
    scan-build \
      -o "$RESULTS/scan-build" \
      --status-bugs \
      -enable-checker alpha.security.ArrayBoundV2 \
      -enable-checker alpha.core.CastSize \
      -enable-checker alpha.core.SizeofPtr \
      make -j"$(nproc)" \
      2>&1 | tee "$RESULTS/scan-build.log"
    ps=("${PIPESTATUS[@]}"); rc=${ps[0]}; tee_rc=${ps[1]}
    if tee_failed scan-build "$tee_rc"; then
        return
    fi
    if [ "$rc" -ne 0 ]; then
        local bugs
        bugs=$(grep -Eo '[0-9]+ bugs? found' "$RESULTS/scan-build.log" | tail -1 || true)
        if [ -n "$bugs" ] || grep -qE 'No bugs found' "$RESULTS/scan-build.log"; then
            echo "advisory: scan-build exited $rc${bugs:+ (${bugs})} — NOT contributing to overall_rc"
        else
            echo "BLOCKING: scan-build exited $rc with NO 'bugs found' marker — analyzer crashed or failed to launch (check $RESULTS/scan-build.log)" >&2
            overall_rc=1
        fi
    fi
}

run_clang_tidy() {
    echo "=== clang-tidy ==="
    if [ ! -f "${NGINX_SRC}/compile_commands.json" ]; then
        echo "compile_commands.json missing — was the image built without the bear step?" >&2
        exit 1
    fi
    # Analyse the single core file via compile_commands. -clang-analyzer-...
    # insecureAPI.DeprecatedOrUnsafeBufferHandling is disabled (it flags every
    # memcpy/memset; core uses them everywhere).
    # FAIL CLOSED on a tool-EXECUTION failure (crash / can't load the TU),
    # distinct from "ran and emitted diagnostics". clang-tidy returns non-zero
    # when it prints diagnostics OR when it genuinely fails; only the latter
    # (non-zero with NO diagnostic line at all) means the analysis did not run.
    # NOTE: declare locals BEFORE the pipeline — a `local` between the pipeline
    # and the PIPESTATUS read would reset PIPESTATUS and capture local's rc (0).
    # CRITICAL: snapshot the WHOLE PIPESTATUS array in ONE statement (`ps=(...)`)
    # before reading any element. A scalar `rc=${PIPESTATUS[0]}` is itself a
    # command that RESETS PIPESTATUS to a 1-element array, so a subsequent
    # `tee_rc=${PIPESTATUS[1]}` would read an UNSET index (always 0 under :-,
    # silently masking a real tee failure). Index the snapshot instead.
    local rc tee_rc ps
    : > "$RESULTS/clang-tidy.log"
    clang-tidy \
      --checks='-*,clang-analyzer-*,cert-*,bugprone-*,-clang-analyzer-security.insecureAPI.DeprecatedOrUnsafeBufferHandling' \
      -p "${NGINX_SRC}/compile_commands.json" \
      "$TARGET_FILE" \
      2>&1 | tee "$RESULTS/clang-tidy.log"
    ps=("${PIPESTATUS[@]}"); rc=${ps[0]}; tee_rc=${ps[1]}
    if tee_failed clang-tidy "$tee_rc"; then
        return
    fi
    # A clean SILENT clang-tidy run (rc 0, empty log) is legitimate — no false
    # positive on emptiness. Only a hard CRASH (rc!=0 AND no diagnostic line at
    # all) means the analysis did not run → fail closed.
    if [ "$rc" -ne 0 ] && ! grep -qE 'warning:|error:|note:' "$RESULTS/clang-tidy.log"; then
        echo "BLOCKING: clang-tidy exited $rc with NO diagnostics — analyzer crashed or failed to load the translation unit (check $RESULTS/clang-tidy.log)" >&2
        overall_rc=1
        return
    fi
    # FAIL CLOSED on a translation-unit processing failure, INDEPENDENT of rc and
    # of the scoped-findings gate. clang-tidy returns non-zero both for genuine
    # findings (-warnings-as-errors) AND for real failures (could not load/parse
    # the TU); a TU-load failure that still emits an UNSCOPED `error:` line would
    # otherwise slip past the "no diagnostics" branch above and reach the scoped
    # gate with overall_rc=0 — a false green, since our function was never
    # analysed. These markers are the genuine clang/clang-tidy fatal phrases and
    # are distinct from normal warning:/bugprone-*/in-scope findings, so they do
    # not false-positive on a real scoped finding.
    if grep -qE 'error: unable to handle compilation|Error while processing|unable to handle compilation|error: no such file or directory|error: cannot open|clang-diagnostic-error|Found compiler error\(s\)' "$RESULTS/clang-tidy.log"; then
        echo "BLOCKING: clang-tidy could not process the translation unit — failing closed (check $RESULTS/clang-tidy.log)" >&2
        overall_rc=1
        return
    fi
    # GATE: only findings inside ngx_http_get_stats_zone() block. The full file
    # is dumped to the log (advisory); the scoped subset gates.
    local scoped
    scoped=$(in_scope "$RESULTS/clang-tidy.log" | grep -E 'warning:|error:' || true)
    if [ -n "$scoped" ]; then
        echo "blocking: clang-tidy finding(s) inside ${FUNC}():" >&2
        printf '%s\n' "$scoped" >&2
        overall_rc=1
    else
        echo "clang-tidy: no findings inside ${FUNC}() (file-wide findings advisory)"
    fi
}

run_cppcheck() {
    echo "=== cppcheck ==="
    # FAIL CLOSED on a tool-EXECUTION failure. cppcheck exits 0 even when it
    # reports findings (we do NOT pass --error-exitcode), so any non-zero rc here
    # means cppcheck itself failed to run — the analysis is invalid, fail closed.
    # NOTE: declare locals BEFORE the pipeline; snapshot the WHOLE PIPESTATUS in
    # ONE statement before indexing. A scalar `rc=${PIPESTATUS[0]}` resets
    # PIPESTATUS, so reading [1] afterwards would lose tee's real status. See the
    # run_clang_tidy comment for the full rationale.
    local rc tee_rc ps
    : > "$RESULTS/cppcheck.log"
    cppcheck \
      -j "$(nproc)" \
      --enable=warning,performance,portability,style \
      --inconclusive \
      --force \
      --std=c11 \
      "${NGINX_INCS[@]}" \
      --suppress=missingIncludeSystem \
      --suppress=unusedFunction \
      --template='{file}:{line}: [{severity}] {id}: {message}' \
      "$TARGET_FILE" \
      2>&1 | tee "$RESULTS/cppcheck.log"
    ps=("${PIPESTATUS[@]}"); rc=${ps[0]}; tee_rc=${ps[1]}
    if tee_failed cppcheck "$tee_rc"; then
        return
    fi
    if [ "$rc" -ne 0 ]; then
        echo "BLOCKING: cppcheck exited $rc — analyzer failed to run (check $RESULTS/cppcheck.log)" >&2
        overall_rc=1
        return
    fi
    # GATE: error-severity findings INSIDE the function only.
    local scoped
    scoped=$(in_scope "$RESULTS/cppcheck.log" | grep -E '\[error\]' || true)
    if [ -n "$scoped" ]; then
        echo "blocking: cppcheck [error] finding(s) inside ${FUNC}():" >&2
        printf '%s\n' "$scoped" >&2
        overall_rc=1
    else
        echo "cppcheck: no [error] findings inside ${FUNC}() (file-wide findings advisory)"
    fi
}

run_gcc_fanalyzer() {
    echo "=== GCC -fanalyzer ==="
    # Build the whole tree warning-only; gate solely on the function-scoped
    # post-process below (core trips -Wanalyzer-* in many places we don't own).
    if ! configure_nginx gcc "-fanalyzer -fanalyzer-verbosity=1"; then
        echo "blocking: configure failed for gcc-fanalyzer — skipping analyzer" >&2
        overall_rc=1
        return
    fi
    cd "$NGINX_SRC"
    # FAIL CLOSED on a build/analyzer execution failure. -fanalyzer runs as part
    # of the compile; the build is configured -Wno-error, so a non-zero make rc
    # means a hard compile/make failure, not a warning. If the build didn't
    # complete, the analysis is incomplete — a green gate would be false.
    # NOTE: declare locals BEFORE the pipeline; snapshot the WHOLE PIPESTATUS in
    # ONE statement before indexing. A scalar `rc=${PIPESTATUS[0]}` resets
    # PIPESTATUS, so reading [1] afterwards would lose tee's real status. See the
    # run_clang_tidy comment for the full rationale.
    local rc tee_rc ps
    : > "$RESULTS/gcc-fanalyzer.log"
    make -j"$(nproc)" 2>&1 | tee "$RESULTS/gcc-fanalyzer.log"
    ps=("${PIPESTATUS[@]}"); rc=${ps[0]}; tee_rc=${ps[1]}
    if tee_failed gcc-fanalyzer "$tee_rc"; then
        return
    fi
    if [ "$rc" -ne 0 ]; then
        echo "BLOCKING: gcc -fanalyzer build exited $rc — compile/make failed, analysis incomplete (check $RESULTS/gcc-fanalyzer.log)" >&2
        overall_rc=1
        return
    fi

    # GATE: any -Wanalyzer-* finding INSIDE ngx_http_get_stats_zone() blocks.
    # in_scope reads a file, so stage the -Wanalyzer- lines into a temp first.
    local scoped tmp
    tmp=$(mktemp)
    grep -E 'warning:.*-Wanalyzer-' "$RESULTS/gcc-fanalyzer.log" 2>/dev/null > "$tmp" || true
    scoped=$(in_scope "$tmp" || true)
    rm -f "$tmp"
    if [ -n "$scoped" ]; then
        echo "blocking: gcc -fanalyzer -Wanalyzer-* finding(s) inside ${FUNC}():" >&2
        printf '%s\n' "$scoped" >&2
        overall_rc=1
    else
        echo "gcc-fanalyzer: no -Wanalyzer-* findings inside ${FUNC}() (core-wide findings advisory)"
    fi
}

run_flawfinder() {
    echo "=== flawfinder ==="
    # flawfinder scans the whole core file; we gate only on level>=4 findings
    # INSIDE the function. --error-level is not used (it would fire file-wide).
    # FAIL CLOSED on a tool-EXECUTION failure. --error-level is intentionally NOT
    # passed (it would gate file-wide), so flawfinder exits 0 even when it lists
    # hits; any non-zero rc here means flawfinder itself crashed — fail closed.
    # NOTE: declare locals BEFORE the pipeline; snapshot the WHOLE PIPESTATUS in
    # ONE statement before indexing. A scalar `rc=${PIPESTATUS[0]}` resets
    # PIPESTATUS, so reading [1] afterwards would lose tee's real status. See the
    # run_clang_tidy comment for the full rationale.
    local rc tee_rc ps
    : > "$RESULTS/flawfinder.log"
    flawfinder --columns --context --minlevel=1 \
      "$TARGET_FILE" \
      2>&1 | tee "$RESULTS/flawfinder.log"
    ps=("${PIPESTATUS[@]}"); rc=${ps[0]}; tee_rc=${ps[1]}
    if tee_failed flawfinder "$tee_rc"; then
        return
    fi
    if [ "$rc" -ne 0 ]; then
        echo "BLOCKING: flawfinder exited $rc — analyzer crashed or failed to run (check $RESULTS/flawfinder.log)" >&2
        overall_rc=1
        return
    fi
    # flawfinder format: "<file>:<line>:  [level] ...". Reuse in_scope, then
    # keep level>=4 ("[4]" or "[5]").
    local scoped
    scoped=$(in_scope "$RESULTS/flawfinder.log" | grep -E '\[(4|5)\]' || true)
    if [ -n "$scoped" ]; then
        echo "blocking: flawfinder level>=4 finding(s) inside ${FUNC}():" >&2
        printf '%s\n' "$scoped" >&2
        overall_rc=1
    else
        echo "flawfinder: no level>=4 findings inside ${FUNC}() (file-wide findings advisory)"
    fi
}

print_summary() {
    echo "========== scoped function: ${FUNC}() lines ${FUNC_START}-${FUNC_END} =========="
    echo
    echo "========== scan-build (advisory, whole tree) =========="
    grep -v '^scan-build: ' "$RESULTS/scan-build.log" 2>/dev/null | grep -v '^$' | head -60
    echo
    echo "========== clang-tidy (findings inside ${FUNC}) =========="
    in_scope "$RESULTS/clang-tidy.log" 2>/dev/null | head -60
    echo
    echo "========== cppcheck (findings inside ${FUNC}) =========="
    in_scope "$RESULTS/cppcheck.log" 2>/dev/null | head -60
    echo
    echo "========== GCC -fanalyzer (findings inside ${FUNC}) =========="
    { local tmp; tmp=$(mktemp); grep -E 'warning:.*-Wanalyzer-' "$RESULTS/gcc-fanalyzer.log" 2>/dev/null > "$tmp" || true; in_scope "$tmp"; rm -f "$tmp"; } | head -60
    echo
    echo "========== flawfinder (findings inside ${FUNC}) =========="
    in_scope "$RESULTS/flawfinder.log" 2>/dev/null | head -60
}

case "$TOOL" in
    scan-build)    run_scan_build ;;
    clang-tidy)    run_clang_tidy ;;
    cppcheck)      run_cppcheck ;;
    gcc-fanalyzer) run_gcc_fanalyzer ;;
    flawfinder)    run_flawfinder ;;
    all)
        run_scan_build
        run_clang_tidy
        run_cppcheck
        run_gcc_fanalyzer
        run_flawfinder
        print_summary
        ;;
    summary)       print_summary ;;
    *)
        echo "Unknown tool: $TOOL" >&2
        echo "Usage: $0 {scan-build|clang-tidy|cppcheck|gcc-fanalyzer|flawfinder|all|summary}" >&2
        exit 2
        ;;
esac

if [ "$overall_rc" -ne 0 ]; then
    echo "run-sast.sh: blocking analyzer(s) reported finding(s) inside ${FUNC}() — overall_rc=${overall_rc}" >&2
fi
exit "$overall_rc"
