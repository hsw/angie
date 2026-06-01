# `test/` — Docker patch-validation harness for the status_zone rlock fast-path

Local tooling that validates the rlock fast-path patch in
`ngx_http_get_stats_zone()` (`src/http/ngx_http_request.c`). Each driver builds
Angie from the local source inside Docker, boots it with `test/conf/angie.conf`,
and drives the HTTP cases in `test/cases/` against the running container.

This is **separate** from the upstream Perl suite in `tests/` (Test::Nginx).
The Perl test for this patch is `tests/status_zone_rlock.t`; run it with
`TEST_ANGIE_BINARY=$(pwd)/../objs/angie prove -v status_zone_rlock.t` from
`tests/`. This Docker harness is additional, local-only patch validation.

## What this validates (and what it does not)

The cases prove the two rlock paths (per-request traffic and `/status/` scrape)
**coexist** under real client concurrency, that per-host counters are correct,
and that an over-cap zone folds overflow onto the zone-name aggregate
(`first_node`) without crashing. They do **not** prove which lock branch the
code took on a given request — branch selection is not observable over HTTP; the
only direct signal is a uprobe on `ngx_rwlock_wlock` (the primary acceptance
gate, run on Linux/prod, not here). None of these tools detect data races:
ASan/UBSan and valgrind memcheck find memory errors, not races; the intentional
lockless `stats_count` read is benign by design and its safety rests on the code
audit, not on any automated detector.

## Prerequisites

- Docker (with `docker compose` for the SAST driver)
- `curl` and coreutils on the host (cases are host-driven over HTTP)

## Drivers

All are run from the repo root, e.g. `bash test/run.sh`.

| Driver | Builds | Runs | Gates on |
|---|---|---|---|
| `test/run.sh` | `test/Dockerfile` (plain build) | all `cases/*.sh` | binary installed, `angie -t` ok, `GET / -> 200`, every case exit 0 |
| `test/asan.sh` | `test/docker/Dockerfile.asan` | `cases/{20,30,40,50}` | any AddressSanitizer error; UBSan `runtime error:` in `ngx_http_request.c` or `ngx_http_core_module.c` (core noise filtered); fails closed if no traffic succeeded |
| `test/valgrind.sh` | `test/docker/Dockerfile.valgrind` | `cases/{20,40,50}` (pure-HTTP subset; ~50x slower) | `definitely lost` > 0 or memcheck `ERROR SUMMARY` > 0 per worker pid (`test/check-valgrind-log.sh`); fails closed if no logs collected |
| `test/sast.sh` | `test/docker/docker-compose.sast.yml` | 5 static analysers in parallel: scan-build, clang-tidy, cppcheck, gcc-fanalyzer, flawfinder | any finding scoped to the patched function `ngx_http_get_stats_zone()` (`test/docker/run-sast.sh`) |

### Env vars

- `run.sh`: `HOST_PORT` (default `18080`)
- `asan.sh`: `HOST_PORT` (default `18091`), `AZ_ASAN_CASES` (default `20 30 40 50`)
- `valgrind.sh`: `HOST_PORT` (default `18092`), `AZ_VALGRIND_CASES`
- `sast.sh`: first arg selects the tool — `all`/`sast` (default), a single tool
  name (`scan-build`, `clang-tidy`, `cppcheck`, `gcc-fanalyzer`, `flawfinder`),
  or `summary`

## Layout

```
test/
  run.sh asan.sh valgrind.sh sast.sh   # the four host-side drivers
  Dockerfile                           # plain build used by run.sh
  check-valgrind-log.sh                # valgrind log gate
  cases/                               # host-driven HTTP test cases
    20-single-host-fastpath.sh         # branch 1 rlock fast path
    30-many-hosts-insert.sh            # branch 3 insert + branch 1 repeat
    40-zone-at-cap-overflow.sh         # branch 2: dedicated capzone:5, fills to
                                       #   exactly the cap, aggregate absorbs overflow
    50-scrape-plus-traffic.sh          # rlock traffic + rlock scrape coexistence
  conf/angie.conf                      # config booted by every driver
  lib/_caselib.sh                      # pass/fail/finish + curl/JSON helpers
  docker/                              # Dockerfiles + compose + suppressions for
                                       #   the asan / valgrind / sast variants
```

## Output

Driver output lands under `tmp/` (gitignored):

- `tmp/asan-logs/` — sanitizer logs (`sanitizer.txt`)
- `tmp/valgrind-logs/` — per-pid memcheck logs
- `tmp/sast-results/` — per-tool SAST output and summary
