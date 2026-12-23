#!/bin/bash
#
# Helpers shared by backup.sh, restore.sh, update.sh, git-update.sh and stop.sh. Not run by itself:
# each of them sources it after _common.sh (or sets the same things itself), so the current folder
# is the package's root and PROJECT is set. The lines it prints come from _ui.sh (language, time).
#
# Maintenance mode is the ECC's own (core-sp, every v1.2 release):
#   - `ecc maintenance:on` sets the Redis key <prefix>:db_migrate:db_migration to "true". Within
#     5 s every ECC process sees it: the POS API (/api/sp/v1/..., the receipts) answers 503
#     «server is under maintenance, please try again later», and the background services (fiscal
#     receipts to SFS, SMS and e-mail) finish the item in progress and give up their leader lock
#     <prefix>:locks:leader:<service>. /api/health stays 200 (seen on 1.2.59 and 1.2.71): it says
#     the API runs, not that it takes requests; GET /api/sp/v1/status is the probe for the latter.
#   - `ecc maintenance:off` deletes the key.
#   - core-prepare (`ecc db:auto-migrate`) sets the same key while it migrates and deletes it when
#     it ends, at every start of the stack.
#   - Redis (kv) keeps nothing on disk: a restart of kv ends maintenance as well.
# So: maintenance on, wait until the POS API answers 503 and no background service holds a lock,
# then stop; after a start, set it again once core-prepare is done, check the services, then off.

# shellcheck source=_ui.sh
source "$(dirname "${BASH_SOURCE[0]}")/_ui.sh"

ECC_STATE_DIR=".ecc-update"
ECC_HISTORY="$ECC_STATE_DIR/history.log"

# ---------------------------------------------------------------------------------------------
# State folder, history, the lock

# Files the scripts create as root in a folder owned by someone else get that folder's owner, so
# the user who cloned the package can still run git and read them.
ecc_own() {
    [ "$(id -u)" = 0 ] || return 0
    chown --reference=. "$@" 2>/dev/null || true
}

# .ecc-update/ holds copies of the configuration (docker/env/*.env may carry passwords): only its
# owner reads it.
ecc_state_dir() {
    if [ ! -d "$ECC_STATE_DIR" ]; then
        mkdir -p "$ECC_STATE_DIR"
        chmod 700 "$ECC_STATE_DIR"
        ecc_own "$ECC_STATE_DIR"
    fi
}

# One line per operation: when, who, what; in English whatever the language, for support. Read it
# with `./bin/update.sh history`.
ecc_log() {
    ecc_state_dir
    local new=0
    [ -f "$ECC_HISTORY" ] || new=1
    printf '%s  %-8s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "${SUDO_USER:-$(id -un)}" "$*" >>"$ECC_HISTORY" 2>/dev/null || true
    [ "$new" = 0 ] || ecc_own "$ECC_HISTORY"
}

# One backup, restore or update at a time. A script started by another one (update.sh runs
# backup.sh) inherits the lock through ECC_LOCK_HELD.
ecc_lock() {
    [ "${ECC_LOCK_HELD:-0}" = 1 ] && return 0
    command -v flock >/dev/null 2>&1 || return 0
    ecc_state_dir
    exec 9>>"$ECC_STATE_DIR/lock"
    ecc_own "$ECC_STATE_DIR/lock"
    if ! flock -n 9; then
        die 'Another operation (a backup, a restore or an update) already runs in this folder. Wait until it ends.'
    fi
    export ECC_LOCK_HELD=1
}

# ---------------------------------------------------------------------------------------------
# The stack: services, roles, states

ecc_cfg() {
    if [ -z "${_ECC_CFG:-}" ]; then
        _ECC_CFG=$(docker compose config --format json 2>/dev/null) || return 1
    fi
    printf '%s' "$_ECC_CFG"
}

# Which service does what, read from docker-compose.yml, so a renamed or added service is still found:
# core-prepare runs db:auto-migrate, the HTTP service runs service:http, the ECC's services are the
# others with the same image; kv and db are the hosts the ECC is configured with.
ecc_roles() {
    [ -n "${PREPARE_SVC:-}" ] && return 0
    local cfg
    cfg=$(ecc_cfg) || return 1
    mapfile -t ALL_SVCS < <(jq -r '.services | keys[]' <<<"$cfg")
    PREPARE_SVC=$(jq -r '[.services | to_entries[] | select((.value.command // "") | tostring | test("db:auto-migrate")) | .key][0] // "core-prepare"' <<<"$cfg")
    HTTP_SVC=$(jq -r '[.services | to_entries[] | select((.value.command // "") | tostring | test("service:http")) | .key][0] // "core-service-http"' <<<"$cfg")
    CORE_IMAGE=$(jq -r --arg s "$PREPARE_SVC" '.services[$s].image // empty' <<<"$cfg")
    mapfile -t CORE_SVCS < <(jq -r --arg s "$PREPARE_SVC" --arg i "$CORE_IMAGE" \
        '.services | to_entries[] | select(.key != $s and .value.image == $i) | .key' <<<"$cfg")
    KV_SVC=$(jq -r --arg s "$PREPARE_SVC" '.services[$s].environment.REDIS_HOST // "kv"' <<<"$cfg")
    DB_SVC=$(jq -r --arg s "$PREPARE_SVC" '.services[$s].environment.DEFAULT_CRDB_HOST // "db"' <<<"$cfg")
    REDIS_PREFIX=$(jq -r --arg s "$PREPARE_SVC" '.services[$s].environment.REDIS_KEY_PREFIX // "ecc-client-0"' <<<"$cfg")
    REDIS_DBN=$(jq -r --arg s "$PREPARE_SVC" '.services[$s].environment.REDIS_DB // "0"' <<<"$cfg")
    # Hosts outside the stack are not services: then the package's own names.
    case " ${ALL_SVCS[*]} " in *" $KV_SVC "*) ;; *) KV_SVC=kv ;; esac
    case " ${ALL_SVCS[*]} " in *" $DB_SVC "*) ;; *) DB_SVC=db ;; esac
    local s
    OTHER_SVCS=()
    for s in "${ALL_SVCS[@]}"; do
        case " $PREPARE_SVC $KV_SVC $DB_SVC " in *" $s "*) continue ;; esac
        OTHER_SVCS+=("$s")
    done
}

# After docker-compose.yml or .env changed (a rollback puts the old ones back): read them again.
ecc_roles_reset() {
    _ECC_CFG=""
    PREPARE_SVC=""
    ecc_roles
}

# A container id per service. update.sh's read-only check turns on a cache (ctr_cache_on), one
# `docker compose ps` for all; anything that creates or recreates containers must not use it.
declare -A _CTR_IDS=()
_CTR_CACHE=0
ctr_cache_on() {
    local s id
    _CTR_IDS=()
    while read -r s id; do
        [ -n "$s" ] && _CTR_IDS[$s]=$id
    done < <(docker compose ps -a --format '{{.Service}} {{.ID}}' 2>/dev/null)
    _CTR_CACHE=1
}
ctr_id() {
    if [ "$_CTR_CACHE" = 1 ]; then
        printf '%s\n' "${_CTR_IDS[$1]:-}"
        return 0
    fi
    docker compose ps -a -q "$1" 2>/dev/null | head -1
}

ctr_field() {
    local id
    id=$(ctr_id "$1")
    [ -n "$id" ] || return 1
    docker inspect -f "$2" "$id" 2>/dev/null
}

# running, exited, restarting, created, paused, dead, or absent
ctr_state() { ctr_field "$1" '{{.State.Status}}' || echo absent; }
ctr_running() { [ "$(ctr_state "$1")" = running ]; }
ctr_health() { ctr_field "$1" '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' || echo none; }
ctr_restarts() { ctr_field "$1" '{{.RestartCount}}' || echo 0; }
ctr_exitcode() { ctr_field "$1" '{{.State.ExitCode}}' || echo -1; }

# Something of the ECC runs (not only Redis): then it may receive requests.
ecc_any_running() {
    local s
    for s in "${ALL_SVCS[@]}"; do
        [ "$s" = "$KV_SVC" ] && continue
        ctr_running "$s" && return 0
    done
    return 1
}

# HTTP status of a path inside the HTTP service (000 when it does not answer).
_http_code() {
    local code
    ctr_running "$HTTP_SVC" || {
        echo 000
        return
    }
    code=$(timeout 15 docker compose exec -T "$HTTP_SVC" curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        "http://127.0.0.1:8080$1" 2>/dev/null </dev/null) || true
    code=${code:0:3}
    echo "${code:-000}"
}

# /api/health: 200 as soon as the API runs, in maintenance too.
http_health() { _http_code /api/health; }

# GET /api/sp/v1/status, behind the same check as the receipts: 503 while the API sees the
# maintenance; out of it another answer (200, or 400/401 without a license or a token).
http_pos_status() { _http_code /api/sp/v1/status; }

# ---------------------------------------------------------------------------------------------
# Redis and maintenance

# Every exec and run below reads nothing: stdin is /dev/null, so they never swallow what the
# person types for the next question.
kv_cli() { timeout 10 docker compose exec -T "$KV_SVC" redis-cli -n "$REDIS_DBN" "$@" 2>/dev/null </dev/null; }

maint_key() { printf '%s' "${REDIS_PREFIX:+$REDIS_PREFIX:}db_migrate:db_migration"; }

# on, off, or unknown (Redis does not run or does not answer)
maint_state() {
    local v
    ctr_running "$KV_SVC" || {
        echo unknown
        return
    }
    v=$(kv_cli GET "$(maint_key)") || {
        echo unknown
        return
    }
    case "$v" in
        true) echo on ;;
        NOAUTH* | ERR* | WRONGTYPE*) echo unknown ;;
        *) echo off ;;
    esac
}

# The background services that still hold their leader lock (one per line; nothing = none).
leader_holders() {
    ctr_running "$KV_SVC" || return 0
    kv_cli --scan --pattern "${REDIS_PREFIX:+$REDIS_PREFIX:}locks:leader:*" | sed 's/.*locks:leader://'
}

# Runs `ecc ARGS` in the stack: inside a running ECC service when there is one, else in a one-off
# container made from core-prepare's definition (it needs only Redis).
ecc_run() {
    local s
    for s in "$HTTP_SVC" "${CORE_SVCS[@]}"; do
        if ctr_running "$s"; then
            timeout 60 docker compose exec -T "$s" ecc "$@" </dev/null
            return
        fi
    done
    timeout 120 docker compose run --rm --no-deps -T "$PREPARE_SVC" ecc "$@" </dev/null
}

# Whether this ECC knows `ecc maintenance:on|off` (every v1.2 release, not v1.1), from `ecc help`
# (quick, needs nothing): an unknown command may wait on Redis until the time limit. Asked once
# per image; stack_start_in_maintenance forgets the answer, the image may have changed.
_ECC_MAINT_CMD=""
ecc_has_maint_cmd() {
    if [ -z "$_ECC_MAINT_CMD" ]; then
        if ecc_run help 2>/dev/null | grep -q 'maintenance:on'; then _ECC_MAINT_CMD=1; else _ECC_MAINT_CMD=0; fi
    fi
    [ "$_ECC_MAINT_CMD" = 1 ]
}

# Maintenance on. Returns 0 when it is on, or when Redis does not run (then nothing of the ECC can
# serve a request either).
maint_on() {
    local out=""
    # A live line: «ecc maintenance:on» runs in a new container, 5-10 s.
    spin_start 'ECC enters maintenance...'
    if ! ctr_running "$KV_SVC"; then
        spin_stop -
        info 'Redis (%s) does not run: ECC cannot take requests, maintenance is not needed.' "$KV_SVC"
        return 0
    fi
    if [ "$(maint_state)" = on ]; then
        spin_stop ok 'ECC is already in maintenance.'
        return 0
    fi
    if ecc_has_maint_cmd; then
        out=$(ecc_run maintenance:on 2>&1) || true
        if [ "$(maint_state)" = on ]; then
            spin_stop ok 'ECC entered maintenance (ecc maintenance:on): new requests get 503.'
            return 0
        fi
    fi
    # An ECC without the command (older than v1.2): the same key, written directly.
    kv_cli SET "$(maint_key)" true >/dev/null || true
    kv_cli PUBLISH "${REDIS_PREFIX:+$REDIS_PREFIX:}maintenance_mode" true >/dev/null || true
    if [ "$(maint_state)" = on ]; then
        spin_stop ok 'ECC entered maintenance (the key in Redis): new requests get 503.'
        return 0
    fi
    spin_stop bad 'Could not put ECC into maintenance.'
    [ -z "$out" ] || printf '%s\n' "$out" | tail -n 5 | indent
    return 1
}

# Maintenance off. Refuses while core-prepare migrates: the migration ends it by itself.
maint_off() {
    ctr_running "$KV_SVC" || return 0
    [ "$(maint_state)" = off ] && return 0
    if [ "$(ctr_state "$PREPARE_SVC")" = running ]; then
        warn 'core-prepare runs (the database migration): the maintenance ends by itself when it is done.'
        return 1
    fi
    if ecc_has_maint_cmd; then ecc_run maintenance:off >/dev/null 2>&1 || true; fi
    if [ "$(maint_state)" != off ]; then
        kv_cli DEL "$(maint_key)" >/dev/null || true
        kv_cli PUBLISH "${REDIS_PREFIX:+$REDIS_PREFIX:}maintenance_mode" true >/dev/null || true
    fi
    [ "$(maint_state)" = off ]
}

# After maint_on: waits until the POS API answers 503 and no background service holds its leader
# lock, then a few seconds more for requests already inside the API. Returns 1 when a lock is
# still held after LIMIT seconds (the caller decides).
maint_wait_quiet() {
    local limit=${1:-180} start=$SECONDS holders code=""
    if ctr_running "$HTTP_SVC"; then
        spin_start 'Waiting for the POS API to answer 503 (maintenance)...'
        while true; do
            code=$(http_pos_status)
            [ "$code" = 503 ] && break
            ((SECONDS - start > 30)) && break
            sleep 2
        done
        if [ "$code" = 503 ]; then
            spin_stop ok 'The POS API answers 503 (maintenance): the cash registers are asked to come back later.'
        else
            spin_stop warn 'The POS API still answers %s, not 503, after 30 s; going on.' "$code"
        fi
    fi
    holders=$(leader_holders | tr '\n' ' ')
    holders=${holders% }
    if [ -n "$holders" ]; then
        spin_start 'Waiting for the background services to finish their work: %s' "$holders"
        while true; do
            holders=$(leader_holders | tr '\n' ' ')
            holders=${holders% }
            [ -z "$holders" ] && break
            if ((SECONDS - start > limit)); then
                spin_stop warn 'After %d s these background services still have work in progress: %s' "$limit" "$holders"
                return 1
            fi
            spin_text 'Waiting for the background services to finish their work: %s' "$holders"
            sleep 2
        done
        spin_stop ok 'The background services (receipts to SFS, SMS, e-mail) stopped cleanly.'
    else
        ok 'The background services (receipts to SFS, SMS, e-mail) stopped cleanly.'
    fi
    spin_start 'The requests already inside the API get %d s to end...' "${ECC_DRAIN_SECONDS:-5}"
    sleep "${ECC_DRAIN_SECONDS:-5}"
    spin_stop -
    return 0
}

# ---------------------------------------------------------------------------------------------
# Stopping and starting

# CockroachDB's own entrypoint (cockroach.sh in the db image) starts the database of a new install
# (an empty volume) in the background and waits for it with `fg`: for that whole first life of the
# container PID 1 is bash, and bash as PID 1 lets Docker's SIGTERM fall (PID 1 ignores a signal it
# has no handler for). `docker stop` then waits its whole time limit and kills the database
# (SIGKILL). After any restart PID 1 is CockroachDB itself, which drains and stops on SIGTERM in
# about a second. Seen on the test server on 2026-12-22 (120 s, then SIGKILL) and in the lab (3 s
# with this, exit code 0, no restart, «server drained and shutdown completed» in its log).
# So: `docker stop` first, then SIGTERM to CockroachDB itself when PID 1 is not CockroachDB. The
# order matters: the container has `restart: always`, and Docker restarts a container that ends by
# itself, not one it was asked to stop.
db_stop_clean() {
    local limit=${1:-120} pid1="" stopper
    ctr_running "$DB_SVC" || return 0
    pid1=$(timeout 10 docker compose exec -T "$DB_SVC" cat /proc/1/comm 2>/dev/null </dev/null) || pid1=""
    if [ -z "$pid1" ] || [ "$pid1" = cockroach ]; then
        docker compose stop -t "$limit" "$DB_SVC" >/dev/null 2>&1 || true
        return 0
    fi
    docker compose stop -t "$limit" "$DB_SVC" >/dev/null 2>&1 &
    stopper=$!
    sleep 1
    # shellcheck disable=SC2016 # runs in the container
    timeout 10 docker compose exec -T "$DB_SVC" sh -c \
        'for d in /proc/[0-9]*; do [ "$(cat "$d/comm" 2>/dev/null)" = cockroach ] && kill -TERM "${d#/proc/}"; done; true' \
        </dev/null >/dev/null 2>&1 || true
    wait "$stopper" 2>/dev/null || true
}

# Stops the whole stack: the ECC's services first (60 s each to finish), then the database (120 s,
# so CockroachDB closes its files cleanly), Redis and the proxy. Shows a live line while it waits.
# Returns 1 if something still runs.
stack_stop() {
    local running
    spin_start 'Stopping the ECC services...'
    docker compose stop -t 60 "${CORE_SVCS[@]}" "$PREPARE_SVC" >/dev/null 2>&1 || true
    spin_text 'Stopping the database (CockroachDB closes its files)...'
    db_stop_clean 120
    spin_text 'Stopping Redis and the proxy...'
    docker compose stop -t 120 >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
        running=$(docker compose ps --status running --status restarting -q 2>/dev/null)
        if [ -z "$running" ]; then
            spin_stop ok 'ECC is stopped: every container.'
            return 0
        fi
        sleep 1
    done
    spin_stop bad 'Some containers still run after the stop:'
    docker compose ps --status running --status restarting | indent
    return 1
}

wait_healthy() {
    local svc=$1 limit=${2:-120} start=$SECONDS h
    while ((SECONDS - start < limit)); do
        h=$(ctr_health "$svc")
        if [ "$h" = healthy ] || { [ "$h" = none ] && ctr_running "$svc"; }; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# CockroachDB answers SQL (readiness), not only "the process runs" (the compose health check).
wait_db_ready() {
    local limit=${1:-300} start=$SECONDS code
    while ((SECONDS - start < limit)); do
        if ctr_running "$DB_SVC"; then
            code=$(timeout 10 docker compose exec -T "$DB_SVC" curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                'http://localhost:8080/health?ready=1' 2>/dev/null </dev/null) || true
            [ "${code:0:3}" = 200 ] && return 0
        fi
        sleep 3
    done
    return 1
}

_prepare_log_tail() {
    docker logs --tail "${1:-10}" "$(ctr_id "$PREPARE_SVC")" 2>&1 | tr -d '\r' | cut -c1-150 | indent
}

# Waits for core-prepare (db:auto-migrate) to end, on the live line its caller started; the line
# shows its last log line every 15 s. Fails when it exits with an error ECC_PREPARE_MAX_FAILS times
# (Docker restarts it by itself on failure), or after LIMIT seconds.
wait_prepare() {
    local limit=${1:-3600} start=$SECONDS st rc rs last="" next=15 maxfails=${ECC_PREPARE_MAX_FAILS:-3}
    while true; do
        st=$(ctr_state "$PREPARE_SVC")
        rs=$(ctr_restarts "$PREPARE_SVC")
        if [ "$st" = exited ]; then
            rc=$(ctr_exitcode "$PREPARE_SVC")
            if [ "$rc" = 0 ]; then
                spin_stop ok 'core-prepare ended well (the database migration).'
                return 0
            fi
            if [ "$rs" -ge "$maxfails" ] || [ "$(ctr_field "$PREPARE_SVC" '{{.HostConfig.RestartPolicy.Name}}')" = no ]; then
                spin_stop bad 'core-prepare failed (code %s). The last lines of its log:' "$rc"
                _prepare_log_tail
                return 1
            fi
        fi
        if [ "$rs" -ge "$maxfails" ]; then
            spin_stop bad 'core-prepare failed %s times and Docker keeps restarting it. The last lines of its log:' "$rs"
            _prepare_log_tail
            return 1
        fi
        if ((SECONDS - start >= limit)); then
            spin_stop bad 'core-prepare did not end in %d minutes.' $((limit / 60))
            return 1
        fi
        if ((SECONDS - start >= next)); then
            last=$(docker logs --tail 1 "$(ctr_id "$PREPARE_SVC")" 2>&1 | tr -d '\r' | cut -c1-110)
            spin_text 'core-prepare works: %s' "$last"
            next=$((next + 15))
        fi
        sleep 3
    done
}

# Starts services: MODE "up" applies docker-compose.yml and .env (new images, new settings, as
# `docker compose up`); MODE "start" starts the containers there are, as they were (`docker
# start`), and creates only the missing ones. On failure Docker's last lines are in _START_OUT.
_START_OUT=""
_start_svcs() {
    local mode=$1 x id out ids=() create=()
    shift
    _START_OUT=""
    if [ "$mode" = up ]; then
        create=("$@")
    else
        for x in "$@"; do
            id=$(ctr_id "$x")
            if [ -n "$id" ]; then ids+=("$id"); else create+=("$x"); fi
        done
    fi
    if [ "${#ids[@]}" -gt 0 ] && ! out=$(docker start "${ids[@]}" 2>&1 >/dev/null); then
        _START_OUT=$(printf '%s\n' "$out" | tail -n 5)
        return 1
    fi
    if [ "${#create[@]}" -gt 0 ] && ! out=$(docker compose up -d --no-deps "${create[@]}" 2>&1); then
        _START_OUT=$(printf '%s\n' "$out" | tail -n 5)
        return 1
    fi
    return 0
}
_start_err() { [ -z "$_START_OUT" ] || printf '%s\n' "$_START_OUT" | indent; }

# Restart counts of the services, as "svc=n svc=n".
_restart_counts() {
    local s out=""
    for s in "$@"; do out+="$s=$(ctr_restarts "$s") "; done
    printf '%s' "$out"
}

# The services of LIST that stopped or restarted since COUNTS (from _restart_counts).
_unstable() {
    local counts=$1 s now
    shift
    for s in "$@"; do
        now="$s=$(ctr_restarts "$s")"
        if ! ctr_running "$s" || [[ " $counts " != *" $now "* ]]; then printf '%s ' "$s"; fi
    done
}

# Starts the stack and keeps it in maintenance until its services are up and checked:
#   1. Redis and the database (until the database answers SQL);
#   2. core-prepare, until it ends (the migrations, when the version changed);
#   3. maintenance on again (core-prepare ended it), then the ECC's services and the proxy;
#   4. checks: every service runs and does not restart, the API answers /api/health with 200 and
#      the POS API with 503 (it is up and sees the maintenance), the services with a health check
#      are healthy.
# MODE: "up" or "start", as for _start_svcs. Returns 1 at the first step that fails, with the stack
# in maintenance as far as it got.
stack_start_in_maintenance() {
    local mode=$1 s counts unstable code t0 settle=${ECC_SETTLE_SECONDS:-25}
    _ECC_MAINT_CMD="" # the image may be another version now

    spin_start 'Starting Redis (%s) and the database (%s)...' "$KV_SVC" "$DB_SVC"
    if ! _start_svcs "$mode" "$KV_SVC" "$DB_SVC"; then
        spin_stop bad 'Cannot start %s and %s.' "$KV_SVC" "$DB_SVC"
        _start_err
        return 1
    fi
    if ! wait_healthy "$KV_SVC" 120; then
        spin_stop bad 'Redis (%s) did not become healthy in 2 minutes.' "$KV_SVC"
        return 1
    fi
    spin_text 'Waiting for the database (%s) to answer queries...' "$DB_SVC"
    if ! wait_db_ready "${ECC_DB_READY_TIMEOUT:-600}"; then
        spin_stop bad 'The database does not answer queries after %d minutes.' $((${ECC_DB_READY_TIMEOUT:-600} / 60))
        return 1
    fi
    spin_stop ok 'Redis and the database answer.'

    spin_start 'core-prepare: the database migration, when the version changed...'
    if ! _start_svcs "$mode" "$PREPARE_SVC"; then
        spin_stop bad 'Cannot start %s.' "$PREPARE_SVC"
        _start_err
        return 1
    fi
    wait_prepare "${ECC_PREPARE_TIMEOUT:-3600}" || return 1

    maint_on || return 1

    spin_start 'Starting the ECC services and the proxy: %s' "${OTHER_SVCS[*]}"
    if ! _start_svcs "$mode" "${OTHER_SVCS[@]}"; then
        spin_stop bad 'Cannot start the services.'
        _start_err
        return 1
    fi

    # Each service must run, and not restart, for a while.
    counts=$(_restart_counts "${OTHER_SVCS[@]}")
    spin_text 'Watching the services for %d s: none may stop or restart...' "$settle"
    sleep "$settle"
    unstable=$(_unstable "$counts" "${OTHER_SVCS[@]}")
    if [ -n "$unstable" ]; then
        spin_stop bad 'Services that stopped or restarted: %s' "$unstable"
        for s in $unstable; do
            bad '%s: %s, restarts: %s. The last lines of its log:' "$s" "$(ctr_state "$s")" "$(ctr_restarts "$s")"
            docker logs --tail 8 "$(ctr_id "$s")" 2>&1 | tr -d '\r' | cut -c1-150 | indent
        done
        return 1
    fi
    spin_stop ok 'All services run and do not restart: %s' "${OTHER_SVCS[*]}"

    # The API is up (/api/health 200) and sees the maintenance (the POS API 503).
    spin_start 'Waiting for the API (%s) to answer...' "$HTTP_SVC"
    t0=$SECONDS
    code=000
    while ((SECONDS - t0 < 90)); do
        code=$(http_health)
        [ "$code" = 200 ] && break
        sleep 3
    done
    if [ "$code" != 200 ]; then
        spin_stop bad 'The API (%s) does not answer: /api/health = %s.' "$HTTP_SVC" "$code"
        return 1
    fi
    code=$(http_pos_status)
    if [ "$code" = 503 ]; then
        spin_stop ok 'The API answers and sees the maintenance (the POS API: 503).'
    else
        spin_stop warn 'The API answers, but the POS API gives %s instead of 503 (the maintenance).' "$code"
    fi
    for s in "${OTHER_SVCS[@]}"; do
        [ "$(ctr_health "$s")" = none ] && continue
        spin_start 'Waiting for %s to become healthy...' "$s"
        if ! wait_healthy "$s" 90; then
            spin_stop bad '%s did not become healthy in 90 s.' "$s"
            return 1
        fi
        spin_stop -
    done
    return 0
}

# The proxy's address as seen from this server (for example https://127.0.0.1:8443), or nothing.
proxy_url() {
    local s addr
    for s in "${OTHER_SVCS[@]}"; do
        addr=$(docker compose port "$s" 443 2>/dev/null | head -1) || continue
        [ -n "$addr" ] || continue
        case "$addr" in
            0.0.0.0:* | "[::]:"* | :::*) addr="127.0.0.1:${addr##*:}" ;;
        esac
        printf 'https://%s' "$addr"
        return 0
    done
    return 1
}

# Maintenance off, then checks that the API answers 200 (inside, and through the proxy when it is
# published) and that nothing restarts for a while. Returns 1 when a check fails. MAINT_ENDED_AT
# says when the ECC could take requests again (empty when maintenance did not end): a rollback
# that restores a backup loses what came after it.
# shellcheck disable=SC2034 # read by update.sh
MAINT_ENDED_AT=""
maint_finish() {
    local t0 code url counts unstable settle=${ECC_SETTLE_SECONDS:-25}
    spin_start 'ECC leaves maintenance...'
    if ! maint_off; then
        spin_stop bad 'Could not take ECC out of maintenance.'
        return 1
    fi
    # shellcheck disable=SC2034 # read by update.sh
    MAINT_ENDED_AT=$(date '+%Y-%m-%d %H:%M:%S')
    spin_stop ok 'ECC left maintenance.'
    spin_start 'Waiting for the API to answer 200...'
    t0=$SECONDS
    code=000
    while ((SECONDS - t0 < 90)); do
        code=$(http_health)
        [ "$code" = 200 ] && break
        sleep 3
    done
    if [ "$code" != 200 ]; then
        spin_stop bad 'The API does not answer 200 after leaving maintenance: /api/health = %s.' "$code"
        return 1
    fi
    # The POS API takes requests again (anything but 503; 400 or 401 without a license or token).
    t0=$SECONDS
    while ((SECONDS - t0 < 30)); do
        code=$(http_pos_status)
        [ "$code" != 503 ] && [ "$code" != 000 ] && break
        sleep 2
    done
    if [ "$code" = 503 ] || [ "$code" = 000 ]; then
        spin_stop bad 'The POS API still answers %s after leaving maintenance.' "$code"
        return 1
    fi
    spin_stop ok 'The API answers 200 and the POS API takes requests again.'
    if url=$(proxy_url); then
        code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${url}/api/health" 2>/dev/null) || true
        if [ "${code:0:3}" = 200 ]; then
            ok 'Through the proxy (%s): 200.' "$url"
        else
            bad 'Through the proxy (%s/api/health): %s.' "$url" "${code:-$(t 'no answer')}"
            return 1
        fi
    fi
    counts=$(_restart_counts "${OTHER_SVCS[@]}")
    spin_start 'Watching the services for %d s: none may stop or restart...' "$settle"
    sleep "$settle"
    unstable=$(_unstable "$counts" "${OTHER_SVCS[@]}")
    if [ -n "$unstable" ]; then
        spin_stop bad 'Stopped or restarted after leaving maintenance: %s' "$unstable"
        return 1
    fi
    spin_stop ok 'Nothing stopped and nothing restarted in %d s.' "$settle"
    return 0
}

# ---------------------------------------------------------------------------------------------
# Versions and volumes

# The ECC's version a container or an image carries (label BUILD_VERSION, for example 1.2.71).
img_version() { docker image inspect "$1" --format '{{index .Config.Labels "BUILD_VERSION"}}' 2>/dev/null; }
ctr_version() { ctr_field "$1" '{{index .Config.Labels "BUILD_VERSION"}}' 2>/dev/null; }

# The ECC's version that runs: the label BUILD_VERSION of the HTTP service, else core-prepare's.
# The HTTP service first: core-prepare runs once and ends, and `docker container prune` (or
# `docker system prune`) removes it then; read from it alone, the version would be empty.
running_version() {
    local v
    v=$(ctr_version "$HTTP_SVC" || true)
    [ -n "$v" ] || v=$(ctr_version "$PREPARE_SVC" || true)
    printf '%s' "$v"
}

# Replaces everything in the volume <project>_<vol> with the archive's content. The archive must
# have been checked before (gzip -t, tar t).
volume_restore() {
    local vol=$1 archive_dir=$2 archive=$3
    docker run --rm \
        -v "${PROJECT}_${vol}:/data" \
        -v "${archive_dir}:/backup:ro" \
        alpine \
        sh -c 'rm -rf /data/* /data/..?* /data/.[!.]* 2>/dev/null; tar xzf "/backup/'"${archive}"'" -C /data'
}

# The archive is complete and readable (gzip CRC, the whole tar stream).
archive_ok() {
    local archive_dir=$1 archive=$2
    docker run --rm -v "${archive_dir}:/backup:ro" alpine \
        sh -c 'gzip -t "/backup/'"${archive}"'" && tar tzf "/backup/'"${archive}"'" >/dev/null'
}
