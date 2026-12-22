#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/_ecc.sh"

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
# Its messages are in Romanian, for the people who run it at the client.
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
    cat <<EOF
Utilizare: $(basename "$0") [-d|--dir FOLDER] [DATA-ORA]

Restaurează părți dintr-un backup. Pentru fiecare element sunteți întrebat dacă îl
restaurați: volumele Docker (${VOLUMES[*]}) și fișierele de configurare salvate
(docker-compose.yml, .env, docker/). Implicit răspunsul este NU pentru fiecare.
Arhivele alese sunt verificate înainte de orice modificare, iar fișierele de
configurare de acum sunt păstrate alături, ca <fișier>.bak-<data-ora>.

Pentru volume, ECC intră întâi în mentenanță (cererile noi primesc 503), rămâne în
ea pe durata backup-ului de siguranță și a restaurării, și iese din ea după ce
serviciile pornite din nou trec verificările.

Argumente:
  DATA-ORA         backup-ul de restaurat, de exemplu 20260619-143000. Fără el
                   vedeți lista backup-urilor (cel mai recent primul).

Opțiuni:
  -d, --dir FOLDER   de unde se citesc backup-urile (implicit ./backups sau
                     variabila BACKUP_DIR); poate fi o cale absolută
  -h, --help         acest mesaj
EOF
}

# Ask a yes/no question that DEFAULTS TO NO. Returns 0 only on an explicit yes.
confirm_no() { ask_no "$1"; }

# Save an existing file/dir aside before it is overwritten, so a restore of the
# config can itself be undone.
save_aside() {
    local path="$1"
    if [ -e "$path" ]; then
        local bak="${path}.bak-${TIMESTAMP}"
        rm -rf "$bak"
        cp -a "$path" "$bak"
        echo "  ${path} de acum este păstrat ca ${bak}"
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
                echo "EROARE: $1 cere un folder."
                usage
                exit 1
            fi
            BACKUP_DIR="$2"
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            echo "EROARE: argument necunoscut: $1"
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
ecc_roles || {
    echo "EROARE: nu pot citi serviciile din docker-compose.yml (docker compose config)."
    exit 1
}

if [ ! -d "$BACKUP_DIR" ]; then
    echo "EROARE: folderul de backup '${BACKUP_DIR}' nu există."
    exit 1
fi

# If no timestamp was given, present a menu of available backups to choose from.
if [ -z "$TIMESTAMP" ]; then
    # Collect available timestamps (one per backup subfolder), newest first.
    mapfile -t TIMESTAMPS < <(ls "$BACKUP_DIR" 2>/dev/null \
        | sed -n 's/^\([0-9]\{8\}-[0-9]\{6\}\)$/\1/p' \
        | sort -r)

    if [ "${#TIMESTAMPS[@]}" -eq 0 ]; then
        echo "EROARE: niciun backup în '${BACKUP_DIR}'."
        echo "Se așteaptă subfoldere AAAALLZZ-HHMMSS/ cu app-*.tar.gz"
        exit 1
    fi

    echo "Backup-uri disponibile:"
    for i in "${!TIMESTAMPS[@]}"; do
        ts="${TIMESTAMPS[$i]}"
        size=$(du -ch "${BACKUP_DIR}/${ts}/app-${ts}.tar.gz" "${BACKUP_DIR}/${ts}/db-${ts}.tar.gz" 2>/dev/null \
            | awk '/total/{print $1}')
        ver=$(backup_info "${BACKUP_DIR}/${ts}/config/ecc-info.env" ECC_VERSION)
        printf "  %2d) %s  (%s)%s\n" "$((i + 1))" "$ts" "${size:-?}" "${ver:+  ECC $ver}"
    done

    read -r -p "Alegeți backup-ul de restaurat [1-${#TIMESTAMPS[@]}, implicit 1]: " choice || choice=""
    choice="${choice:-1}"
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#TIMESTAMPS[@]}" ]; then
        echo "EROARE: alegere greșită: '${choice}'."
        exit 1
    fi
    TIMESTAMP="${TIMESTAMPS[$((choice - 1))]}"
    echo "Backup ales: ${TIMESTAMP}"
fi

# Each run's archives live together in their own timestamped subfolder, e.g.
# backups/20260620-081714/{app,db}-20260620-081714.tar.gz
RUN_DIR="${BACKUP_DIR}/${TIMESTAMP}"
CONFIG_DIR="${RUN_DIR}/config"

if [ ! -d "$RUN_DIR" ]; then
    echo "EROARE: backup-ul nu există: ${RUN_DIR}"
    exit 1
fi

# Resolve to an absolute path so docker -v works whether BACKUP_DIR was given
# as a relative or an absolute path.
RUN_DIR_ABS=$(cd "$RUN_DIR" && pwd)

# --- Choose what to restore (every item defaults to NO) ---------------------
echo
echo "Alegeți ce restaurați din backup-ul ${TIMESTAMP} (implicit NU pentru fiecare):"

RESTORE_VOLS=()
for vol in "${VOLUMES[@]}"; do
    archive="${RUN_DIR}/${vol}-${TIMESTAMP}.tar.gz"
    if [ ! -f "$archive" ]; then
        echo "  - volumul '${vol}': nu are arhivă în acest backup, îl sar"
        continue
    fi
    if confirm_no "  Restaurez volumul '${vol}'? ÎNLOCUIEȘTE toate datele din ${PROJECT}_${vol}"; then
        RESTORE_VOLS+=("$vol")
    fi
done

RESTORE_COMPOSE=0
RESTORE_ENV=0
RESTORE_DOCKER=0
if [ -f "${CONFIG_DIR}/docker-compose.yml" ] && confirm_no "  Restaurez docker-compose.yml? Îl suprascrie pe ./docker-compose.yml"; then
    RESTORE_COMPOSE=1
fi
if [ -f "${CONFIG_DIR}/.env" ] && confirm_no "  Restaurez .env? Îl suprascrie pe ./.env"; then
    RESTORE_ENV=1
fi
if [ -d "${CONFIG_DIR}/docker" ] && confirm_no "  Restaurez fișierele din docker/? Suprascrie ./docker"; then
    RESTORE_DOCKER=1
fi

nvols=${#RESTORE_VOLS[@]}
if [ "$nvols" -eq 0 ] && [ "$RESTORE_COMPOSE" -eq 0 ] && [ "$RESTORE_ENV" -eq 0 ] && [ "$RESTORE_DOCKER" -eq 0 ]; then
    echo "Nu ați ales nimic de restaurat. Nu am schimbat nimic."
    exit 0
fi

# Verify every selected volume archive exists and is intact BEFORE we touch
# anything. A corrupt archive must be caught here, while the live volumes are
# still untouched -- otherwise we would wipe the volume and then fail to
# extract, losing the data entirely.
if [ "$nvols" -gt 0 ]; then
    echo "Verific arhivele alese..."
    for vol in "${RESTORE_VOLS[@]}"; do
        archive="${RUN_DIR}/${vol}-${TIMESTAMP}.tar.gz"
        # gzip -t checks the gzip CRC; tar tz then verifies the tar stream is
        # fully readable. Run both inside the same alpine image we restore with.
        if ! archive_ok "$RUN_DIR_ABS" "${vol}-${TIMESTAMP}.tar.gz"; then
            echo "EROARE: arhiva este coruptă sau nu poate fi citită: ${archive}"
            echo "Restaurarea se oprește; nu am schimbat nimic."
            exit 1
        fi
        echo "  OK: ${archive}"
    done

    # A database written by a newer ECC cannot be read by an older one: compare
    # the backup's version with the images this stack would start.
    bver=$(backup_info "${CONFIG_DIR}/ecc-info.env" ECC_VERSION)
    cver=$(img_version "$CORE_IMAGE" || true)
    if [ -n "$bver" ] && [ -n "$cver" ] && [ "$bver" != "$cver" ]; then
        newest=$(printf '%s\n%s\n' "$bver" "$cver" | sort -V | tail -1)
        if [ "$newest" = "$bver" ]; then
            echo
            echo "ATENȚIE: backup-ul a fost făcut de ECC ${bver}, mai nou decât ECC ${cver}, pe care"
            echo "         l-ar porni acest folder. Un ECC mai vechi nu poate lucra cu o bază de date"
            echo "         mai nouă. Aduceți întâi ECC la ${bver} sau mai nou (sudo ./bin/update.sh apply),"
            echo "         apoi restaurați."
            if ! confirm_no "Restaurez totuși?"; then
                echo "Oprit; nu am schimbat nimic."
                exit 1
            fi
        else
            echo "Notă: backup-ul a fost făcut de ECC ${bver}; la pornire core-prepare îl migrează la ${cver}."
        fi
    fi
fi

DO_SAFETY=1
echo
if ! ask_yes "Fac întâi un backup al stării de ACUM (ca să puteți reveni)?"; then
    DO_SAFETY=0
    echo "Fără backup înainte de restaurare."
fi

START_AFTER=1
if [ "$nvols" -gt 0 ] && ! ecc_any_running; then
    if ! ask_yes "ECC nu rulează acum. Îl pornesc după restaurare?"; then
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
    if [ "$VOLUMES_DONE" = 1 ]; then
        echo
        echo "EROARE: volumele au fost restaurate, dar ECC nu a pornit curat sau nu a trecut"
        echo "        verificările. Rămâne oprit sau în mentenanță, ca să nu primească cereri."
        echo "        Diagnostic: sudo ./bin/diag.sh"
        if [ -n "$SAFETY_TS" ]; then
            echo "        Starea de dinainte de restaurare este în backup-ul ${SAFETY_TS}:"
            echo "        sudo ./bin/restore.sh -d '${BACKUP_DIR}' ${SAFETY_TS}"
        fi
        ecc_log "restore ${TIMESTAMP}: volume restaurate, pornirea a EȘUAT${SAFETY_TS:+ (starea de dinainte: backup ${SAFETY_TS})}"
    elif [ "$RESTORE_STARTED" = 1 ]; then
        echo
        echo "EROARE: restaurarea nu s-a terminat. ECC rămâne OPRIT: o bază de date restaurată"
        echo "        pe jumătate nu trebuie să primească cereri."
        if [ -n "$SAFETY_TS" ]; then
            echo "        Starea de dinainte este în backup-ul ${SAFETY_TS}:"
            echo "        sudo ./bin/restore.sh -d '${BACKUP_DIR}' ${SAFETY_TS}"
        fi
        echo "        Diagnostic: sudo ./bin/diag.sh"
        ecc_log "restore ${TIMESTAMP}: EȘUAT în timpul restaurării${SAFETY_TS:+ (starea de dinainte: backup ${SAFETY_TS})}"
    elif [ "$STOPPED" = 1 ]; then
        echo "A apărut o eroare înainte să înlocuiesc vreo dată; pornesc ECC din nou..."
        if stack_start_in_maintenance start && maint_finish; then
            echo "ECC rulează din nou, neschimbat."
        else
            echo "ATENȚIE: ECC nu a pornit curat. Verificați cu: sudo ./bin/diag.sh"
        fi
        ecc_log "restore ${TIMESTAMP}: EȘUAT înainte de orice schimbare; ECC pornit din nou"
    elif [ "$MAINT_SET" = 1 ]; then
        maint_off || echo "ATENȚIE: ECC a rămas în mentenanță. Ieșire: sudo ./bin/update.sh maintenance off"
        ecc_log "restore ${TIMESTAMP}: EȘUAT înainte de orice schimbare"
    fi
}
trap on_exit EXIT

if [ "$nvols" -gt 0 ] && ecc_any_running; then
    echo
    echo "ECC intră în mentenanță (fără cereri noi; serviciile de fundal termină ce au în lucru)..."
    if maint_on; then
        MAINT_SET=1
        maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" ||
            echo "  Continui: la oprire fiecare serviciu mai are 60 s să termine."
    else
        echo "ATENȚIE: nu am putut pune ECC în mentenanță; îl opresc direct."
    fi
fi

if [ "$DO_SAFETY" = 1 ]; then
    echo "Backup înainte de restaurare..."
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
    if ECC_BACKUP_TIMESTAMP="$SAFETY_TS" "$(dirname "${BASH_SOURCE[0]}")/backup.sh" "${safety_args[@]}"; then
        echo "Backup-ul de dinainte de restaurare este gata: ${SAFETY_TS}"
        [ "$nvols" -gt 0 ] && STOPPED=1
    else
        echo "ATENȚIE: backup-ul de dinainte de restaurare nu s-a terminat curat."
        SAFETY_TS=""
        if ! confirm_no "Continui restaurarea fără el?"; then
            echo "Oprit."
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
        echo "Opresc ECC pentru o restaurare consistentă..."
        STOPPED=1
        if ! stack_stop; then
            echo "EROARE: unele containere rulează încă după oprire."
            echo "Opresc restaurarea, ca să nu stric volumele."
            exit 1
        fi
    fi
    echo "Toate containerele sunt oprite."

    RESTORE_STARTED=1
    for vol in "${RESTORE_VOLS[@]}"; do
        archive="${vol}-${TIMESTAMP}.tar.gz"
        echo "Restaurez volumul ${PROJECT}_${vol} <- ${RUN_DIR}/${archive}"
        # Wipe the current contents of the volume, then extract the archive.
        volume_restore "$vol" "$RUN_DIR_ABS" "$archive"
    done
    VOLUMES_DONE=1
    echo "Volumele sunt restaurate."

    if [ "$START_AFTER" = 1 ]; then
        echo "Pornesc ECC (în mentenanță până trec verificările)..."
        stack_start_in_maintenance start || exit 1
        if [ "$WAS_MAINT" = on ]; then
            echo "ECC era în mentenanță înainte de restaurare; rămâne în mentenanță."
            echo "Ieșire: sudo ./bin/update.sh maintenance off"
        else
            maint_finish || exit 1
        fi
    else
        echo "ECC rămâne oprit, cum ați ales. Porniți-l cu: ./bin/start.sh"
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
    echo "docker-compose.yml restaurat"
fi
if [ "$RESTORE_ENV" -eq 1 ]; then
    save_aside .env
    cp "${CONFIG_DIR}/.env" .env
    echo ".env restaurat"
fi
if [ "$RESTORE_DOCKER" -eq 1 ]; then
    save_aside docker
    rm -rf docker
    cp -a "${CONFIG_DIR}/docker" docker
    echo "docker/ restaurat"
fi

if [ "$RESTORE_COMPOSE" -eq 1 ] || [ "$RESTORE_ENV" -eq 1 ] || [ "$RESTORE_DOCKER" -eq 1 ]; then
    echo
    echo "NOTĂ: fișierele de configurare sunt restaurate, dar containerele care rulează"
    echo "folosesc încă configurația de dinainte. Aplicați-o în siguranță (backup,"
    echo "mentenanță, verificări, rollback) cu:"
    echo "    sudo ./bin/update.sh apply"
    echo "(poate recrea containerele cu versiunile imaginilor din configurația restaurată)."
fi

DONE=1
items="${RESTORE_VOLS[*]}"
[ "$RESTORE_COMPOSE" -eq 1 ] && items+=" docker-compose.yml"
[ "$RESTORE_ENV" -eq 1 ] && items+=" .env"
[ "$RESTORE_DOCKER" -eq 1 ] && items+=" docker/"
ecc_log "restore ${TIMESTAMP}: OK (${items# })${SAFETY_TS:+, starea de dinainte: backup ${SAFETY_TS}}"
echo "Gata. Backup-ul ${TIMESTAMP} este restaurat."
