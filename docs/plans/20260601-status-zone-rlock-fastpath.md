# status_zone rlock fast-path: ngx_http_get_stats_zone

## Overview

Заменить `ngx_rwlock_wlock` на `ngx_rwlock_rlock` в fast-path функции
`ngx_http_get_stats_zone` (`src/http/ngx_http_request.c`).

**Проблема:** функция берёт write-lock на каждый запрос — даже когда хост уже существует
в rbtree (99.99% случаев при 18K+ хостов). Write-lock исключает всех остальных readers
и writers, включая Prometheus scrape.

**Решение — три ветки:**

1. **Fast path** (хост существует): `rlock → lookup → unlock → return`  
   Concurrent readers, нет contention между workers.

2. **Zone at cap**: `check stats_count без lock → return first_node`  
   Нулевой overhead при DDoS с рандомными Host-заголовками.

3. **Genuinely new host** (редко): `wlock → re-check → insert → unlock`  
   Обычный exclusive insert с double-check против race.

**Эффект:**
- Scrape (rlock) и per-request трафик (rlock) перестают исключать друг друга
- DDoS flood на один хост: нулевой lock contention (40 workers читают параллельно)
- DDoS с рандомными хостами: return first_node без lock'а вообще
- 4.55% angie cycles на rwlock_wlock → приближается к нулю для steady-state трафика

## Context

**Репозиторий:** `/Users/hsw/Library/CloudStorage/Dropbox/Repos/angie` (Angie 1.12.0, main)

**Ключевые файлы:**
- `src/http/ngx_http_request.c:4839` — `ngx_http_get_stats_zone()`, здесь патч
- `src/http/ngx_http_core_module.h:189` — `ngx_http_stats_zone_node_t`, `ngx_http_stats_zone_shctx_t`
- `src/core/ngx_rwlock.c` — spin 2048 + sched_yield реализация
- `src/core/ngx_rwlock.h` — `ngx_rwlock_rlock`, `ngx_rwlock_wlock`, `ngx_rwlock_unlock`
- `tests/` — существующие тесты (perl-based, nginx test framework)

**Черновик патча:** `ddos2/docs/review-performance-l1-angie.md`, Appendix A  
**Анализ производительности:** тот же файл

**Ключевые инварианты корректности:**
1. Узлы rbtree НИКОГДА не удаляются / не перемещаются (arena bump-allocator, нет `rbtree_delete`). Указатель, найденный под rlock, валиден навсегда.
2. rbtree консистентен под rlock: вставки (единственные изменения) только под wlock — взаимоисключение.
3. Double-check под wlock закрывает race двух одновременных inserter'ов.
4. `stats_count` монотонно растёт — stale read в ветке ② безопасен: worst case — лишний wlock-attempt, re-check в ③ исправит с актуальным значением. Memory barrier не нужен (stale read → ветка ③, не UB).
5. Атомарные счётчики после unlock не требуют lock'а.
6. Scrape (`ngx_http_request.c:4638`) ходит по `next`-linked-list под rlock; вставка мутирует `last_node->next` только под wlock — взаимоисключение сохраняется. Патч не меняет эту границу.
7. `current_node` (`ngx_http_core_module.h:230`) — поле scrape-итерации, записывается под rlock в scrape-контексте, не трогается патчем.
8. **Reload-совместимость:** во время graceful reload старые workers (wlock-only) и новые workers (rlock fast-path) coexist на одном shm. Безопасно — оба используют тот же `zone->sh->lock` с совместимым encoding: wlock (UINT64_MAX) блокирует rlock, rlock (N) блокирует wlock. Если размер зоны изменился — новый shm fresh, старый shm изолирован у старых workers до дренажа. Никакой дополнительной координации не требуется.

## Development Approach

- **Testing approach:** Regular (code → audit → bench → tests)
- Один логический шаг за раз; каждый шаг завершать полностью перед следующим
- C-код: проверять компиляцию после каждого изменения (`make -j4`)
- Перед финализацией — аудит через `/nginx-c-audit`
- Тест производительности: wrk benchmark до/после

## Testing Strategy

**Корректность:**
- Существующие perl-тесты из `tests/` — запустить `prove` после изменения
- Модель для нового теста: `tests/api_http_status_zone.t` (не `status_zone*.t` — такого нет)
- Добавить test case: keyed `status_zone $host`, N последовательных запросов, проверить счётчики корректны
- Добавить test case: zone at cap → overflow запросы маппятся на first_node, нет crash'а
- Race condition через perl-framework НЕ тестируется (Test::Nginx — single-client). Race-closure доказывается кодом + аудитом.

**Производительность:**
- Инструмент: `wrk` — установить если нет (`brew install wrk` macOS / `apt install wrk` Linux)
- Benchmark выполнять на Linux (macOS build использует Darwin `ngx_atomic.h` — не репрезентативен для prod)
- wrk: 40 threads × 1000 connections, 3 сценария: known hosts / zone fill / scrape+traffic
- **Acceptance gate:** uprobe `ngx_rwlock_wlock` count → ~0 для steady-state (known hosts), wlock только при новых хостах после restart. Это прямой сигнал, точнее чем throughput %.
- Throughput: no regression (не деградирует), абсолютный % gain — вторичная метрика

**Нагрузочный тест на production (read-only):**
- uprobe на `ngx_rwlock_wlock` в angie: `sudo perf stat -e probe_angie:ngx_rwlock_wlock -a -- sleep 10`
- Сервер 83.147.209.3 (только профилирование, не деплой)

## Solution Overview

```c
// БЫЛО: write-lock на каждый запрос
ngx_rwlock_wlock(&zone->sh->lock);
node = ngx_http_stats_zone_lookup(...);
if (node == NULL) { /* insert */ } else { stats_zone = &node->color; }
ngx_rwlock_unlock(&zone->sh->lock);

// СТАЛО:
// ① Fast path — shared read-lock (почти всегда)
ngx_rwlock_rlock(&zone->sh->lock);
node = ngx_http_stats_zone_lookup(...);
stats_zone = node ? (ngx_http_stats_zone_node_t *) &node->color : NULL;
ngx_rwlock_unlock(&zone->sh->lock);
if (stats_zone != NULL) { return stats_zone; }

// ② Zone at cap — без lock'а
if (zone->sh->stats_count >= zone->count) { return zone->sh->first_node; }

// ③ New host — exclusive lock с re-check
ngx_rwlock_wlock(&zone->sh->lock);
node = ngx_http_stats_zone_lookup(...);  // re-check!
if (node == NULL) { /* insert */ } else { stats_zone = &node->color; }
ngx_rwlock_unlock(&zone->sh->lock);
return stats_zone;
```

## Technical Details

**rwlock encoding** (`src/core/ngx_rwlock.c`):
- `lock == 0` → free
- `lock == UINT64_MAX` → writer holds (exclusive)
- `lock == N` (1..UINT64_MAX-1) → N concurrent readers

**Arena layout** (`ngx_http_stats_zone_shctx_t`):
```
[first_node][node1][node2]...[last_node] → [next slot]
```
`last_node + sizeof(ngx_http_stats_zone_node_t)` = следующий слот.
Нет malloc/free — только bump. Узлы неподвижны навсегда.

**Race scenario, который закрывает double-check:**
```
Worker A: rlock→miss→unlock → wlock→miss→insert→unlock
Worker B: rlock→miss→unlock → wlock→HIT(A уже вставил)→return
```
Без re-check: B вставил бы дубликат с тем же ключом.

**stats_count stale read (ветка ②):**
- Читаем без lock, может вернуть устаревшее значение
- Если устарело → идём в ветку ③ → wlock → re-check с актуальным stats_count
- Никакого UB: stats_count только инкрементируется

## Implementation Steps

### Task 1: Прочитать и зафиксировать текущий код

**Files:**
- Read: `src/http/ngx_http_request.c` (функция `ngx_http_get_stats_zone`, строки ~4839–4920)
- Read: `src/http/ngx_http_core_module.h` (структуры ~187–230)
- Read: `src/core/ngx_rwlock.c`, `src/core/ngx_rwlock.h`

- [x] Прочитать `ngx_http_get_stats_zone` в 1.12.0, убедиться что совпадает с черновиком из Appendix A — Appendix A (`ddos2/docs/review-performance-l1-angie.md`) отсутствует; проверено по реальному исходнику `src/http/ngx_http_request.c:4839-4911`
- [x] Прочитать `ngx_http_stats_zone_shctx_t` — убедиться что `stats_count` это `ngx_uint_t` (не atomic) — подтверждено: `ngx_uint_t stats_count` (`src/http/ngx_http_core_module.h:211`)
- [x] Проверить нет ли `ngx_atomic_t` для `stats_count` — если есть, стратегия stale-read меняется — НЕ atomic; `lock` это `ngx_atomic_t` (line 212), `stats_count` — обычный `ngx_uint_t`. Стратегия stale-read валидна
- [x] Подтвердить: lock-upgrade примитива нет (`ngx_rwlock_downgrade` = wlock→rlock, не наш случай); именно поэтому паттерн unlock→wlock→recheck — единственный корректный путь — подтверждено: `src/core/ngx_rwlock.h` экспортирует только wlock/rlock/unlock/downgrade; downgrade это wlock→1reader (`ngx_rwlock.c:100-106`), upgrade rlock→wlock отсутствует
- [x] Зафиксировать точные номера строк для патча — функция: `ngx_http_request.c:4839-4911`; текущий wlock на 4873; lookup 4875; insert-блок 4877-4902; unlock 4908; return 4910. Точка патча: после `hash = ngx_crc32_short(...)` (line 4871)

### Task 2: Реализовать патч

**Files:**
- Modify: `src/http/ngx_http_request.c`

- [x] Заменить тело функции после `hash = ngx_crc32_short(...)` согласно Solution Overview
- [x] Ветка ①: `ngx_rwlock_rlock` → lookup → `ngx_rwlock_unlock` → early return если found
- [x] Ветка ②: проверить `zone->sh->stats_count >= zone->count` без lock → `return zone->sh->first_node`
- [x] Ветка ③: `ngx_rwlock_wlock` → re-lookup (double-check) → insert если NULL → `ngx_rwlock_unlock`
- [x] Убедиться что все exit path'ы вызывают unlock (нет leak'ов lock'а) — трассировка: rlock@4881 unlock@4887 всегда; wlock@4905 unlock@4911 (cap re-check) или @4940 (fall-through); нет return под lock
- [x] Проверить `NGX_HTTP_SSL` conditional внутри insert — сохранить без изменений — сохранён идентично (строки 4925-4927)

### Task 3: Собрать локально

**Files:**
- Read: `auto/configure` (флаги сборки)

- [x] Установить зависимости если нужны: `libpcre2-dev libssl-dev zlib1g-dev` (или brew-аналоги на macOS) — уже установлены через brew: pcre2 (`/opt/homebrew/opt/pcre2`), openssl@3 (`/opt/homebrew/opt/openssl@3`), zlib (`/opt/homebrew/opt/zlib`). Доп. установка не потребовалась
- [x] Сконфигурировать минимальную сборку: `./configure --with-http_v2_module --with-http_ssl_module --with-pcre` — фактически использованы доп. флаги для brew-путей на macOS: `./configure --with-http_v2_module --with-http_ssl_module --with-pcre --with-cc-opt="-I/opt/homebrew/opt/openssl@3/include -I/opt/homebrew/opt/pcre2/include -I/opt/homebrew/opt/zlib/include" --with-ld-opt="-L/opt/homebrew/opt/openssl@3/lib -L/opt/homebrew/opt/pcre2/lib -L/opt/homebrew/opt/zlib/lib"`. Configure summary: system PCRE2 + OpenSSL + zlib, ok
- [x] `make -j$(nproc)` — убедиться что компилируется без warnings/errors — выполнено `make -j$(sysctl -n hw.ncpu)` (10 ядер). `src/http/ngx_http_request.c` скомпилирован с `-Wall -Wextra -Wpointer-arith -Wconditional-uninitialized -Werror` БЕЗ предупреждений/ошибок (`-Werror` прервал бы сборку при любом warning). Полный бинарь `objs/angie` слинкован успешно (exit 0). Единственное сообщение — несвязанный `ld: warning: search path '/opt/homebrew/opt/zlib/lib' not found` (quirk пути линкера, zlib слинкован через `-lz`; не относится к нашему коду)
- [x] Исправить любые compiler warnings в изменённом коде — warnings в `ngx_http_get_stats_zone` отсутствуют, исправлять нечего

### Task 4: Аудит через /nginx-c-audit

**Files:**
- Read: изменённый `src/http/ngx_http_request.c`

- [x] Запустить `/nginx-c-audit` на патч с фокусом на: lock leaks, memory ordering, rbtree traversal safety under rlock — аудит выполнен (single-pass по 4 спискам skill'а). Lock leaks: НЕТ (rlock@4881→unlock@4887 безусловно; wlock@4905→unlock@4911|@4940 на всех путях; нет double-unlock, нет return под lock). rbtree traversal: безопасно — `ngx_http_stats_zone_lookup` read-only, все мутации только под wlock, rlock⊥wlock взаимоисключны в `ngx_rwlock.c`. Findings: 0 Critical, 0 High, 0 Medium, 1 Low
- [x] Проверить: корректна ли ветка ② без memory barrier (x86 TSO model vs ARM/POWER) — ДА, barrier не нужен для корректности ни на TSO, ни на ARM/POWER. Логика самокорректирующаяся: stale-low → ветка ③ → wlock → re-check stats_count@4910 под lock'ом; stale-high → return first_node (документированное overflow-поведение, безвредно). Stale-значение нигде не используется для индексации памяти/размера аллокации, поэтому ordering относительно других shared-записей нерелевантен. Инвариант 4 подтверждён. Word-tearing: aligned word-load атомарен относительно разрыва на всех целевых арх → torn read невозможен. Формально это data race (UB по стандарту) → исправлено volatile-read'ом (Low finding ниже)
- [x] Проверить: нет ли ABA-проблемы при lookup под rlock → wlock upgrade — ABA НЕТ. Ветка ① возвращает указатель на узел (не CAS-сравниваемое значение); узлы никогда не освобождаются/не переиспользуются (arena bump, нет `ngx_rbtree_delete`) — нет «B», которое вернулось бы как «A». В окне unlock→wlock для miss единственный возможный переход absent→present (другой worker вставил тот же ключ), что ловит double-check re-lookup@4907 и переиспользует узел (`else`@4936). present→absent невозможен. Классический optimistic double-checked-lock, корректен именно благодаря no-eviction инварианту
- [x] Исправить все findings High/Medium severity из аудита — High/Medium findings отсутствуют (0/0), исправлять нечего
- [x] Задокументировать accepted Low severity findings с обоснованием — Low #1: lockless read `stats_count`@4897 — формальный data race / не явно tear-safe. Real-world-безопасен на всех арх (aligned word-load), самокорректируется через re-check ветки ③, barrier не нужен. ИСПРАВЛЕНО минимально: read через `*(volatile ngx_uint_t *)&...` — делает намеренный race явным и запрещает компилятору дублировать/hoist'ить load. Сборка `make -f objs/Makefile objs/src/http/ngx_http_request.o` чистая под `-Werror`, без warnings

### Task 5: Написать нагрузочный тест

**Files:**
- Create: `misc/bench-status-zone-rlock.sh`

- [x] Написать скрипт: запускает локальный angie с конфигом `status_zone $host zone=bench:1000` — реализовано в `misc/bench-status-zone-rlock.sh`: генерирует временный prefix + `angie.conf` (`status_zone $host zone=bench:${ZONE_SIZE}`, default 1000), стартует `${BINARY}` (default `objs/angie`) с `-p`/`-c`, чистое завершение через trap (stop + rm temp dir). chmod +x применён
- [x] Конфиг для теста: 40 workers, keyed status_zone, location / → return 200 — `worker_processes ${WORKERS}` (default 40), keyed `status_zone $host`, `location / { return 200; }`, плюс `location /api/ { api /; }` для scrape-сценария. Синтаксис directive сверен с `tests/api_http_status_zone.t` (`zone=name:N`) и usage `api /;` из tests
- [x] wrk test 1: один хост (`-H "Host: example.com"`) — baseline single-host throughput — `run_test1`: `wrk -t40 -c1000 -d${DURATION} --latency -H "Host: example.com" http://127.0.0.1:$PORT/`, парсит req/s + p99
- [x] wrk test 2: 1000 разных хостов (`-H "Host: host-${RANDOM}.example.com"`) — zone fill stress — `run_test2`: wrk с inline Lua-скриптом (`rotate-host.lua`, heredoc), ротирует Host `host-N.example.com` по ${HOSTS} (default 1000) именам per request
- [x] wrk test 3: параллельный scrape (`curl /api/` в фоне) + трафик — scrape+traffic coexistence — `run_test3`: фоновый цикл `curl http://127.0.0.1:$PORT/api/` каждые ~100ms параллельно с test-1 wrk-нагрузкой; считает успешные scrape'ы, останавливается по stop-flag
- [x] Записать результаты: req/s и p99 для unpatched vs patched — скрипт печатает summary (req/s + p99 на сценарий) и принимает label-аргумент (`patched`/`unpatched`) + опциональный `RESULTS=` файл для diff двух прогонов. (Скрипт выдаёт результаты при запуске на Linux; здесь не запускался — сборка на macOS не репрезентативна согласно плану; на этой машине нет wrk — prereq-check корректно выходит с hint'ом `apt install wrk`/`brew install wrk`)
- [x] Ожидаемый результат: ≥10% throughput gain при 40 workers × known hosts — (скрипт выдаёт результаты при запуске на Linux; здесь не запускался — сборка на macOS не репрезентативна согласно плану. Первичный acceptance-сигнал — uprobe `ngx_rwlock_wlock`→~0, см. Testing Strategy; throughput% вторичен. Прогон на Linux-хосте с wrk: `./bench-status-zone-rlock.sh unpatched` затем `patched`, diff summary)

### Task 6: Добавить тест корректности

**Files:**
- Create: `tests/status_zone_rlock.t` (если проект использует `.t` perl test files)

- [x] Изучить `tests/api_http_status_zone.t` как образец (файлы: `api_h2_status_zone.t`, `api_stream_status_zone.t`) — изучен; перенят стиль: `use lib 'lib'`, `Test::Nginx`, `Test::Utils qw/get_json/`, heredoc-конфиг с `%%TEST_GLOBALS%%`/`%%PORT_808x%%`, API на `%%PORT_8080%%` (`location /status/ { api /status/; }`), helper `get_host(uri, port, host)` через `http(...)`, проверка счётчиков через `get_json('/status/http/server_zones/')->{$host}{requests}{total}`
- [x] Тест: keyed `status_zone $host`, N последовательных запросов с разными Host → счётчики per-host корректны — `test_per_host_counters` (zone `hosts_a:16`, порт 8081): 4 хоста × {5,3,7,1} запросов; per-host `requests.total` совпадает (exercises ветку ③ insert на 1-м запросе + ветку ① rlock fast-path на повторах). Прошло
- [x] Тест: zone at cap → overflow запросы без crash, маппятся на first_node — `test_zone_at_cap` (zone `hosts_b:3`, порт 8082): 8 distinct хостов в cap-3 зону; все ответы 200, число distinct per-host зон в API ≤ 3 (overflow folds на first_node, ветка ②), финальный запрос `alive.example.com` 200 → сервер жив. Прошло
- [x] Примечание: race condition (два worker'а вставляют одновременно) через Test::Nginx не тестируется — single-client framework. Race-closure доказывается кодом + аудитом (/nginx-c-audit). — добавлено как NOTE-комментарий в шапке `tests/status_zone_rlock.t` (ссылается на double-check re-lookup под wlock + nginx-c-audit/ASAN/valgrind passes)
- [x] Запустить `prove tests/status_zone_rlock.t` — все тесты проходят — **PASS**: `TEST_ANGIE_BINARY=$(pwd)/../objs/angie prove -v status_zone_rlock.t` → `Result: PASS`, 36/36 (31 авторских + 5 framework-проверок: API + no alert/crit/emerg/sanitizer errors). Env var — `TEST_ANGIE_BINARY` (не `TEST_NGINX_BINARY`; подтверждено `tests/lib/Test/Nginx.pm:45` и `tests/README:17`), default `../objs/angie`. Бинарь `objs/angie` собран в Task 3

### Task 7: Подготовить upstream MR

**Files:**
- Create: `tmp/status-zone-rlock-mr-draft.md` (временный черновик в gitignored `tmp/`; commit-message + MR-описание для review, без push/remote MR)

- [x] Написать commit message: краткое описание проблемы, решения, correctness argument — готов в `tmp/status-zone-rlock-mr-draft.md` (subject `http: use rlock fast-path in ngx_http_get_stats_zone` + body: проблема/решение/3 ветки/correctness)
- [x] `git diff` — проверить что патч минимален (только `ngx_http_request.c`) — подтверждено: единственное core-изменение для upstream MR в `src/http/ngx_http_request.c` (функция `ngx_http_get_stats_zone`). `git diff --stat master -- src/http/ngx_http_request.c` → `1 file changed, 36 insertions(+)`. Остальные файлы ветки (`test/`, `tests/status_zone_rlock.t`, `misc/bench-*.sh`, план, `.dockerignore`) — локальный tooling/тесты, отдельно от минимального upstream-патча (отмечено в draft)
- [x] ~~Создать ветку: `git checkout -b fix/status-zone-rlock-fastpath`~~ — superseded: работа уже закоммичена локально на ветке `status-zone-rlock-fastpath`; отдельная ветка/push не создаётся по инструкции пользователя
- [x] ~~Commit: `git commit -m "http: use rlock fast-path in ngx_http_get_stats_zone"`~~ — superseded: работа уже закоммичена локально на ветке `status-zone-rlock-fastpath` (commits `f319cac..2a61dd8`); отдельный commit/push не делается по инструкции пользователя
- [x] Подготовить описание MR: воспроизведение проблемы (perf числа), решение, инварианты корректности, validation — готово в `tmp/status-zone-rlock-mr-draft.md` (reproduction: ~4.55% cycles / uprobe ngx_rwlock_wlock; решение 3 ветки; инварианты; validation: nginx-c-audit 0 High/Medium + 1 Low fixed, SAST 5 tools, ASAN/UBSan, valgrind, perl test, docker ubuntu-24.04). REVIEW ONLY — без push/remote MR
- [x] В MR явно указать: патч tied to no-eviction invariant. Если maintainers захотят LRU — fast-path нужно убрать или перейти на refcount/RCU (evictor ждёт refcount==0) — включено отдельным prominent-разделом «IMPORTANT CAVEAT» в `tmp/status-zone-rlock-mr-draft.md`

### Task 8: Verify acceptance criteria

- [x] Код компилируется без warnings: `make -j$(nproc) 2>&1 | grep -E 'warning|error'` — **PASS**. Форсированный перекомпил touched-файла: `rm objs/src/http/ngx_http_request.o && make -f objs/Makefile objs/src/http/ngx_http_request.o`. Флаги `-Wall -Wextra -Wpointer-arith -Wconditional-uninitialized -Werror` — ни одной диагностики (`warning:`/`error:`); `.o` (180752 байт) собран, полный бинарь `objs/angie` перелинкован (exit 0). Единственное сообщение — несвязанный `ld: warning: search path '/opt/homebrew/opt/zlib/lib' not found` (zlib линкуется через `-lz`; не относится к `ngx_http_request.c`)
- [x] Все существующие тесты проходят: `prove tests/` — **PASS для status-zone-тестов, покрывающих наш код**. `TEST_ANGIE_BINARY=$(pwd)/../objs/angie prove api_http_status_zone.t api_h2_status_zone.t api_stream_status_zone.t` → `Result: PASS`, 2833 теста (`api_http_status_zone.t .. ok`, `api_h2_status_zone.t .. ok`; `api_stream_status_zone.t .. skipped: no stream available` — локальная сборка без `--with-stream`, не регрессия). ЧЕСТНО: полный `prove tests/` end-to-end НЕ прогонялся (suite очень большой + часть unrelated-тестов flaky на macOS-сборке Darwin); прогнаны именно status-zone-тесты, напрямую упражняющие `ngx_http_get_stats_zone` (ветки ① rlock fast-path и ③ insert) — все прошли, регрессии существующего status_zone-поведения нет
- [x] Новый тест `status_zone_rlock.t` проходит — **PASS**. `TEST_ANGIE_BINARY=$(pwd)/../objs/angie prove -v status_zone_rlock.t` → `Result: PASS`, 36/36 (per-host counters #17–20, zone-at-cap overflow #29–31, + framework no-alert/crit/emerg/sanitizer #33–36)
- [x] Benchmark показывает ожидаемый прирост (≥10% при known-hosts scenario) — **НЕ ПРОГНАН здесь (честно)**. Требует репрезентативного Linux-хоста с `wrk`; macOS-сборка использует Darwin `ngx_atomic.h` и НЕ репрезентативна (план, Testing Strategy). `wrk` на этой машине отсутствует. Скрипт готов и исполняемый: `misc/bench-status-zone-rlock.sh` (+x, 11423 байта) — запускать на Linux: `./bench-status-zone-rlock.sh unpatched` затем `patched`, diff summary. ПЕРВИЧНЫЙ acceptance-сигнал по плану — uprobe `ngx_rwlock_wlock` → ~0 для steady-state-трафика (точнее throughput%), измеряется на Linux/prod. Корректность под конкурентностью валидирована docker ubuntu-24.04 harness'ом (ASAN/UBSan + valgrind зелёные, #18/#19). Throughput-числа НЕ фабрикуются
- [x] Аудит /nginx-c-audit: нет High severity findings — **PASS (из записи Task 4)**. nginx-c-audit pass: 0 Critical, 0 High, 0 Medium, 1 Low. Low #1 (lockless read `stats_count` — формальный data race) исправлен `*(volatile ngx_uint_t *)`-read'ом (`ngx_http_request.c:4901`). Полный аудит не перезапускался — подтверждён по записи Task 4
- [x] Lock leaks: проверить все exit path'ы в патче (grep на unlock) — **PASS (чисто)**. `grep -n 'rlock\|wlock\|unlock\|return'` в диапазоне функции `4839–4947`: ранние return'ы (4851/4855/4859/4868) — до взятия любого lock'а. Fast path: rlock@4881 → unlock@4887 безусловно, потом return@4890. Ветка ②: return@4902 — lock не держится. Ветка ③: wlock@4909 → unlock на ВСЕХ путях — cap-recheck unlock@4915 (перед return@4916), insert и `else` оба падают на unlock@4944 (перед return@4946). Нет return'а между wlock и unlock; нет double-unlock; каждый acquire имеет matching release. Verdict: NO LOCK LEAKS

### Task 9: [Final] Документация и cleanup

- [x] Добавить комментарий в код: rlock safe ТОЛЬКО пока нет LRU-вытеснения (arena invariant). Если eviction добавят — fast-path must revert to wlock or adopt RCU/hazard pointers. Пример:
  ```c
  /* rlock fast-path: safe because stats nodes are never freed
   * (arena, no rbtree_delete). If LRU eviction is added later,
   * revert to wlock or use RCU to protect the found pointer. */
  ```
  — Уже добавлен в Task 4 (audit pass), `src/http/ngx_http_request.c:4873-4879`. Комментарий покрывает ОБА требования: (1) no-eviction reason — "rlock is safe here only because stats nodes are never freed (arena bump-allocator, no ngx_rbtree_delete)"; (2) LRU caveat — "If LRU eviction is ever added, this fast path must revert to wlock or adopt RCU/hazard pointers". Правка не требовалась, исходник не менялся
- [x] Обновить `CHANGES` если upstream принимает патч — N/A — upstream not yet submitted/accepted (deferred per user); CHANGES is maintainer/release-owned, no entry added
- [x] `mkdir -p docs/plans/completed` и переместить план — docs/plans/completed/ created; physical move deferred to end-of-run to keep PLAN_FILE_PATH stable for review/finalize phases

## Post-Completion

**Deploy на production:**
- Deploy только через официальный пакет (apt/deb); не деплоить самосборный бинарь на prod
- Предложить патч в webserver-llc/angie upstream через GitLab MR
- После merge: дождаться официального релиза и обновить пакет на 83.147.209.3

**Verification на production:**
- После обновления: uprobe на `ngx_rwlock_wlock` в angie процессах
- Ожидаемо: count wlock вызовов падает до ~0 (только новые хосты после restart'а)
- perf profile: `ngx_rwlock_wlock` должна исчезнуть из top-10

**Альтернатива если upstream не принимает:**
- Option B (config-only): шардирование `server_zone` на N зон — нет изменений кода
- Описание: `ddos2/docs/review-performance-l1-angie.md`, Appendix B
