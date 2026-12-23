#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
# shellcheck source=_ecc.sh
source "$CURRENT_SCRIPT_PATH/_ecc.sh"

# Restore selected parts of a backup: the docker volumes (app + db) and/or the
# captured configuration (docker-compose.yml, .env, docker/ env files).
#
# Restore is interactive and opt-in per item: you are asked about each piece
# separately and the default for every restore item is NO -- you must press 'y'.
# Then you are offered a backup of the CURRENT state (default YES) so a wrong
# choice can be undone. Every question comes before the first change.
#
# Maintenance mode, as in backup.sh: before the stack is stopped the ECC enters
# maintenance (new requests get 503, the background services finish their
# current item), and it stays there through the safety backup and the restore,
# so nothing is written between the two. After the restore the stack starts in
# maintenance, its services are checked, then maintenance ends.
# Its messages come from _ui.sh: the chosen language, each line with the local time.
#
# Usage: bin/restore.sh [-d|--dir BACKUP_DIR] [TIMESTAMP]
#   -d, --dir   Directory to restore backups from. Defaults to ./backups, or the
#               BACKUP_DIR env var. May be absolute or outside the project.
#   TIMESTAMP   The backup timestamp to restore, e.g. 20260619-143000.
#               If omitted, you are shown a menu of available backups.

# PROJECT is resolved from docker-compose.yml in _common.sh. Note it reflects
# the CURRENT compose file, so volumes are restored into the currently running
# project's volumes -- which is why volumes are restored BEFORE any compose/env
# file is swapped in below.
VOLUMES=("app" "db")

# Where to read backups from; mirror backup.sh (env var + -d/--dir override).
BACKUP_DIR="${BACKUP_DIR:-backups}"

usage() {
    ui_help restore <<'EOF'
Usage: sudo ./bin/restore.sh [-d|--dir FOLDER] [--lang xx] [DATE-TIME]

Restores parts of a backup. For each item you are asked whether to restore it:
the Docker volumes (app, db) and the saved configuration files
(docker-compose.yml, .env, docker/). The default answer is NO for each.
The chosen archives are checked before any change, and the configuration files
of now are kept beside them, as <file>.bak-<date-time>.

For the volumes, ECC first enters maintenance (new requests get 503), stays in it
through the safety backup and the restore, and leaves it after the services,
started again, pass the checks.

Arguments:
  DATE-TIME          the backup to restore, for example 20260619-143000. Without
                     it you see the list of backups (the newest first).

Options:
  -d, --dir FOLDER   where the backups are read from (default ./backups or the
                     variable BACKUP_DIR); an absolute path works
  --lang xx          language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh)
  -h, --help         this help
EOF
}

# Save an existing file/dir aside before it is overwritten, so a restore of the
# config can itself be undone.
save_aside() {
    local path="$1"
    if [ -e "$path" ]; then
        local bak="${path}.bak-${TIMESTAMP}"
        rm -rf "$bak"
        cp -a "$path" "$bak"
        item '%s of now is kept as %s' "$path" "$bak"
    fi
}

# A key of a backup's ecc-info.env (written by backup.sh since the update tools).
backup_info() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | tail -1 | tr -d '\r'
}

TIMESTAMP=""
while [ $# -gt 0 ]; do
    case "$1" in
        -d | --dir)
            if [ -z "${2:-}" ]; then
                bad '%s needs a folder.' "$1"
                usage
                exit 1
            fi
            BACKUP_DIR="$2"
            shift 2
            ;;
        --lang)
            shift
            [ $# -gt 0 ] && shift
            ;;
        --lang=*) shift ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            bad 'Unknown argument: %s' "$1"
            usage
            exit 1
            ;;
        *)
            TIMESTAMP="$1"
            shift
            ;;
    esac
done

ecc_lock
ecc_roles || die 'Cannot read the services from docker-compose.yml (docker compose config).'

[ -d "$BACKUP_DIR" ] || die 'The backup folder %s does not exist.' "$BACKUP_DIR"

# If no timestamp was given, present a menu of available backups to choose from.
if [ -z "$TIMESTAMP" ]; then
    # Collect available timestamps (one per backup subfolder), newest first.
    mapfile -t TIMESTAMPS < <(ls "$BACKUP_DIR" 2>/dev/null \
        | sed -n 's/^\([0-9]\{8\}-[0-9]\{6\}\)$/\1/p' \
        | sort -r)

    if [ "${#TIMESTAMPS[@]}" -eq 0 ]; then
        bad 'No backup in %s.' "$BACKUP_DIR"
        item 'Expected: subfolders YYYYMMDD-HHMMSS/ with app-*.tar.gz'
        exit 1
    fi

    say 'The backups:'
    for i in "${!TIMESTAMPS[@]}"; do
        ts="${TIMESTAMPS[$i]}"
        size=$(du -ch "${BACKUP_DIR}/${ts}/app-${ts}.tar.gz" "${BACKUP_DIR}/${ts}/db-${ts}.tar.gz" 2>/dev/null \
            | awk '/total/{print $1}')
        ver=$(backup_info "${BACKUP_DIR}/${ts}/config/ecc-info.env" ECC_VERSION)
        printf "  %2d) %s  (%s)%s\n" "$((i + 1))" "$ts" "${size:-?}" "${ver:+  ECC $ver}"
    done

    printf -v now '%(%H:%M:%S)T' -1
    read -r -p "${C_DIM}[$now]${C_RST} $(t 'Choose the backup to restore [1-%d, default 1]:' "${#TIMESTAMPS[@]}") " choice || choice=""
    choice="${choice:-1}"
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#TIMESTAMPS[@]}" ]; then
        die 'Wrong choice: %s' "$choice"
    fi
    TIMESTAMP="${TIMESTAMPS[$((choice - 1))]}"
    info 'Chosen backup: %s' "$TIMESTAMP"
fi

# Each run's archives live together in their own timestamped subfolder, e.g.
# backups/20260620-081714/{app,db}-20260620-081714.tar.gz
RUN_DIR="${BACKUP_DIR}/${TIMESTAMP}"
CONFIG_DIR="${RUN_DIR}/config"

[ -d "$RUN_DIR" ] || die 'The backup does not exist: %s' "$RUN_DIR"

# Resolve to an absolute path so docker -v works whether BACKUP_DIR was given
# as a relative or an absolute path.
RUN_DIR_ABS=$(cd "$RUN_DIR" && pwd)

# --- Choose what to restore (every item defaults to NO) ---------------------
say 'Choose what to restore from the backup %s (the default is NO for each):' "$TIMESTAMP"

RESTORE_VOLS=()
for vol in "${VOLUMES[@]}"; do
    archive="${RUN_DIR}/${vol}-${TIMESTAMP}.tar.gz"
    if [ ! -f "$archive" ]; then
        info 'The volume %s: no archive in this backup, skipped.' "$vol"
        continue
    fi
    if ask_no 'Restore the volume %s? It REPLACES all the data in %s' "$vol" "${PROJECT}_${vol}"; then
        RESTORE_VOLS+=("$vol")
    fi
done

RESTORE_COMPOSE=0
RESTORE_ENV=0
RESTORE_DOCKER=0
if [ -f "${CONFIG_DIR}/docker-compose.yml" ] && ask_no 'Restore docker-compose.yml? It overwrites ./docker-compose.yml'; then
    RESTORE_COMPOSE=1
fi
if [ -f "${CONFIG_DIR}/.env" ] && ask_no 'Restore .env? It overwrites ./.env'; then
    RESTORE_ENV=1
fi
if [ -d "${CONFIG_DIR}/docker" ] && ask_no 'Restore the files in docker/? It overwrites ./docker'; then
    RESTORE_DOCKER=1
fi

nvols=${#RESTORE_VOLS[@]}
if [ "$nvols" -eq 0 ] && [ "$RESTORE_COMPOSE" -eq 0 ] && [ "$RESTORE_ENV" -eq 0 ] && [ "$RESTORE_DOCKER" -eq 0 ]; then
    info 'Nothing chosen to restore. Nothing changed.'
    exit 0
fi

# Verify every selected volume archive exists and is intact BEFORE we touch
# anything. A corrupt archive must be caught here, while the live volumes are
# still untouched -- otherwise we would wipe the volume and then fail to
# extract, losing the data entirely.
if [ "$nvols" -gt 0 ]; then
    for vol in "${RESTORE_VOLS[@]}"; do
        archive="${RUN_DIR}/${vol}-${TIMESTAMP}.tar.gz"
        # gzip -t checks the gzip CRC; tar tz then verifies the tar stream is
        # fully readable. Run both inside the same alpine image we restore with.
        if ! spin_run 'Checking %s (gzip and tar)...' "$archive" -- archive_ok "$RUN_DIR_ABS" "${vol}-${TIMESTAMP}.tar.gz"; then
            bad 'The archive is corrupt or cannot be read: %s' "$archive"
            info 'The restore stops; nothing was changed.'
            exit 1
        fi
    done

    # A database written by a newer ECC cannot be read by an older one: compare
    # the backup's version with the images this stack would start.
    bver=$(backup_info "${CONFIG_DIR}/ecc-info.env" ECC_VERSION)
    cver=$(img_version "$CORE_IMAGE" || true)
    if [ -n "$bver" ] && [ -n "$cver" ] && [ "$bver" != "$cver" ]; then
        newest=$(printf '%s\n%s\n' "$bver" "$cver" | sort -V | tail -1)
        if [ "$newest" = "$bver" ]; then
            warn 'The backup was made by ECC %s, newer than ECC %s, which this folder would start. An older ECC cannot work with a newer database. Bring ECC to %s or newer first (sudo ./bin/update.sh apply), then restore.' "$bver" "$cver" "$bver"
            if ! ask_no 'Restore anyway?'; then
                info 'Stopped; nothing was changed.'
                exit 1
            fi
        else
            info 'Note: the backup was made by ECC %s; at the start core-prepare migrates it to %s.' "$bver" "$cver"
        fi
    fi
fi

DO_SAFETY=1
if ! ask_yes 'First a backup of the state of NOW (so you can go back)?'; then
    DO_SAFETY=0
    info 'No backup before the restore.'
fi

START_AFTER=1
if [ "$nvols" -gt 0 ] && ! ecc_any_running; then
    if ! ask_yes 'ECC does not run now. Start it after the restore?'; then
        START_AFTER=0
    fi
fi

# --- From here on, things change ---------------------------------------------
WAS_MAINT=$(maint_state)
MAINT_SET=0
STOPPED=0
RESTORE_STARTED=0
VOLUMES_DONE=0
SAFETY_TS=""
DONE=0

on_exit() {
    [ "$DONE" = 1 ] && return
    _ui_spin_kill
    if [ "$VOLUMES_DONE" = 1 ]; then
        bad 'The volumes are restored, but ECC did not start cleanly or did not pass the checks. It stays stopped or in maintenance, so it takes no requests.'
        item 'Diagnosis: sudo ./bin/diag.sh'
        if [ -n "$SAFETY_TS" ]; then
            item 'The state before the restore is in the backup %s:' "$SAFETY_TS"
            item '%s' "sudo ./bin/restore.sh -d '${BACKUP_DIR}' ${SAFETY_TS}"
        fi
        ecc_log "restore ${TIMESTAMP}: volumes restored, the start FAILED${SAFETY_TS:+ (the state before: backup ${SAFETY_TS})}"
    elif [ "$RESTORE_STARTED" = 1 ]; then
        bad 'The restore did not finish. ECC stays STOPPED: a database restored halfway must take no requests.'
        if [ -n "$SAFETY_TS" ]; then
            item 'The state before is in the backup %s:' "$SAFETY_TS"
            item '%s' "sudo ./bin/restore.sh -d '${BACKUP_DIR}' ${SAFETY_TS}"
        fi
        item 'Diagnosis: sudo ./bin/diag.sh'
        ecc_log "restore ${TIMESTAMP}: FAILED during the restore${SAFETY_TS:+ (the state before: backup ${SAFETY_TS})}"
    elif [ "$STOPPED" = 1 ]; then
        warn 'An error before any data was replaced; starting ECC again...'
        if stack_start_in_maintenance start && maint_finish; then
            ok 'ECC runs again, unchanged.'
        else
            bad 'ECC did not start cleanly. Check it with: sudo ./bin/diag.sh'
        fi
        ecc_log "restore ${TIMESTAMP}: FAILED before any change; ECC started again"
    elif [ "$MAINT_SET" = 1 ]; then
        maint_off || bad 'ECC stayed in maintenance. To end it: sudo ./bin/update.sh maintenance off'
        ecc_log "restore ${TIMESTAMP}: FAILED before any change"
    fi
}
trap on_exit EXIT

if [ "$nvols" -gt 0 ] && ecc_any_running; then
    if maint_on; then
        MAINT_SET=1
        maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" ||
            info 'Going on: at the stop each service still has 60 s to finish.'
    else
        warn 'Could not put ECC into maintenance; stopping it directly.'
    fi
fi

if [ "$DO_SAFETY" = 1 ]; then
    say 'A backup before the restore...'
    # Its own folder, never the one being restored: one second later if needed.
    SAFETY_TS=$(date +%Y%m%d-%H%M%S)
    while [ -e "${BACKUP_DIR}/${SAFETY_TS}" ]; do
        sleep 1
        SAFETY_TS=$(date +%Y%m%d-%H%M%S)
    done
    safety_args=(-d "$BACKUP_DIR")
    # With volumes to restore, the stack stays stopped and in maintenance after
    # the safety backup: nothing is written between the two.
    [ "$nvols" -gt 0 ] && safety_args+=(--leave-stopped)
    if ECC_BACKUP_TIMESTAMP="$SAFETY_TS" "$CURRENT_SCRIPT_PATH/backup.sh" "${safety_args[@]}"; then
        ok 'The backup before the restore is ready: %s' "$SAFETY_TS"
        [ "$nvols" -gt 0 ] && STOPPED=1
    else
        warn 'The backup before the restore did not end cleanly.'
        SAFETY_TS=""
        if ! ask_no 'Go on with the restore without it?'; then
            info 'Stopped.'
            exit 1
        fi
        # After its failure backup.sh started the stack again and ended the
        # maintenance: back into maintenance before the stop below.
        if [ "$nvols" -gt 0 ] && ecc_any_running && maint_on; then
            MAINT_SET=1
            maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" || true
        fi
    fi
fi

# --- Restore volumes first (uses the CURRENT compose file/project) -----------
if [ "$nvols" -gt 0 ]; then
    if [ "$STOPPED" = 0 ]; then
        say 'Stopping ECC, so the restore is consistent...'
        STOPPED=1
        if ! stack_stop; then
            bad 'The restore stops here, so the volumes are not damaged.'
            exit 1
        fi
    else
        ok 'Every container is stopped (by the backup before the restore).'
    fi

    RESTORE_STARTED=1
    for vol in "${RESTORE_VOLS[@]}"; do
        archive="${vol}-${TIMESTAMP}.tar.gz"
        # Wipe the current contents of the volume, then extract the archive.
        spin_run 'Restoring the volume %s <- %s...' "${PROJECT}_${vol}" "${RUN_DIR}/${archive}" -- \
            volume_restore "$vol" "$RUN_DIR_ABS" "$archive"
    done
    VOLUMES_DONE=1
    ok 'The volumes are restored.'

    if [ "$START_AFTER" = 1 ]; then
        say 'Starting ECC (in maintenance until the checks pass)...'
        stack_start_in_maintenance start || exit 1
        if [ "$WAS_MAINT" = on ]; then
            info 'ECC was in maintenance before the restore; it stays in maintenance.'
            item 'To end it: sudo ./bin/update.sh maintenance off'
        else
            maint_finish || exit 1
        fi
    else
        info 'ECC stays stopped, as you chose. Start it with: ./bin/start.sh'
    fi
    VOLUMES_DONE=0
    RESTORE_STARTED=0
    STOPPED=0
fi

# --- Restore config files (after volumes, so the stop/start above used the
#     current, consistent compose file) ---------------------------------------
if [ "$RESTORE_COMPOSE" -eq 1 ]; then
    save_aside docker-compose.yml
    cp "${CONFIG_DIR}/docker-compose.yml" docker-compose.yml
    ok '%s restored.' docker-compose.yml
fi
if [ "$RESTORE_ENV" -eq 1 ]; then
    save_aside .env
    cp "${CONFIG_DIR}/.env" .env
    ok '%s restored.' .env
fi
if [ "$RESTORE_DOCKER" -eq 1 ]; then
    save_aside docker
    rm -rf docker
    cp -a "${CONFIG_DIR}/docker" docker
    ok '%s restored.' docker/
fi

if [ "$RESTORE_COMPOSE" -eq 1 ] || [ "$RESTORE_ENV" -eq 1 ] || [ "$RESTORE_DOCKER" -eq 1 ]; then
    info 'NOTE: the configuration files are restored, but the running containers still use the configuration from before. Apply it safely (backup, maintenance, checks, rollback) with:'
    item '%s' 'sudo ./bin/update.sh apply'
    item '(it may recreate the containers with the image versions of the restored configuration).'
fi

DONE=1
items="${RESTORE_VOLS[*]}"
[ "$RESTORE_COMPOSE" -eq 1 ] && items+=" docker-compose.yml"
[ "$RESTORE_ENV" -eq 1 ] && items+=" .env"
[ "$RESTORE_DOCKER" -eq 1 ] && items+=" docker/"
ecc_log "restore ${TIMESTAMP}: OK (${items# })${SAFETY_TS:+, the state before: backup ${SAFETY_TS}}"
ok 'Done in %s. The backup %s is restored.' "$(ui_elapsed)" "$TIMESTAMP"
