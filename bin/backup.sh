#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/_ecc.sh"

# Backup the named docker volumes (app + db) into ./backups as tar.gz archives.
# The ECC is put in maintenance first (the API answers 503, the background
# services finish what they are doing), then the stack is stopped so
# CockroachDB's data directory is in a consistent state, then started again,
# checked, and taken out of maintenance once the archives are written.
# Its messages are in Romanian, for the people who run it at the client.

# PROJECT is resolved from docker-compose.yml in _common.sh.
VOLUMES=("app" "db")

# Where to write backups. Defaults to ./backups (relative to the project root),
# overridable via the BACKUP_DIR env var or the -d/--dir option. May be an
# absolute path or a path outside the project.
BACKUP_DIR="${BACKUP_DIR:-backups}"

# --leave-stopped: used by update.sh and restore.sh, which go on with the stack
# stopped and in maintenance, so no request is accepted between the backup and
# what they do next.
LEAVE_STOPPED=0

usage() {
    cat <<EOF
Utilizare: $(basename "$0") [-d|--dir FOLDER] [--leave-stopped]

Salvează volumele Docker (${VOLUMES[*]}) și configurația în arhive tar.gz, într-un
subfolder cu data și ora. Întâi ECC intră în mentenanță (cererile noi primesc 503,
serviciile de fundal termină ce au în lucru), apoi este oprit, pentru ca baza de
date să fie salvată într-o stare consistentă. După arhivare este pornit din nou,
verificat și scos din mentenanță. Spațiul liber este verificat înainte, iar
fiecare arhivă este verificată după ce a fost scrisă.

Opțiuni:
  -d, --dir FOLDER   unde se scrie backup-ul (implicit ./backups sau variabila
                     BACKUP_DIR); poate fi o cale absolută sau în afara proiectului
  --leave-stopped    nu pornește ECC după backup (folosită de update.sh și
                     restore.sh; porniți-l apoi cu ./bin/start.sh)
  -h, --help         acest mesaj
EOF
}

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
        --leave-stopped)
            LEAVE_STOPPED=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "EROARE: argument necunoscut: $1"
            usage
            exit 1
            ;;
    esac
done

ecc_lock
ecc_roles || {
    echo "EROARE: nu pot citi serviciile din docker-compose.yml (docker compose config)."
    exit 1
}

# update.sh names the backup itself (ECC_BACKUP_TIMESTAMP), to find it after.
TIMESTAMP="${ECC_BACKUP_TIMESTAMP:-$(date +%Y%m%d-%H%M%S)}"

# Each run's archives live together in their own timestamped subfolder, e.g.
# backups/20260620-081714/{app,db}-20260620-081714.tar.gz
RUN_DIR="${BACKUP_DIR}/${TIMESTAMP}"

# Require this much headroom over the worst-case (uncompressed) size before we
# consider the disk "definitely big enough".
SAFETY_MARGIN="1.10"

# The archives are written and checked with the small image alpine (Docker Hub).
# Without it the stack would be stopped first and the backup would fail after:
# fetch it now, while nothing has changed.
if ! docker image inspect alpine >/dev/null 2>&1; then
    echo "Descarc imaginea alpine (folosită pentru arhive)..."
    if ! docker pull -q alpine >/dev/null; then
        echo "EROARE: imaginea alpine lipsește și nu poate fi descărcată de pe Docker Hub."
        echo "        Backup-ul nu a început; ECC nu a fost oprit."
        exit 1
    fi
fi

mkdir -p "$RUN_DIR"

# Resolve to an absolute path so docker -v works whether BACKUP_DIR was given
# as a relative or an absolute path.
RUN_DIR_ABS=$(cd "$RUN_DIR" && pwd)

# Format a byte count as a human-readable size (1024-based).
human() {
    awk -v b="${1:-0}" 'BEGIN{
        split("B KB MB GB TB PB", u, " ");
        i = 1; while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s\n" : "%.1f %s\n"), b, u[i]
    }'
}

# --- Pre-flight: is there enough disk space to make this backup? ------------
# Estimate the archive size and compare it against the free space on the
# filesystem that holds ./backups, so we fail fast instead of producing a
# truncated archive when the disk is full. All measurements here are read-only
# and happen BEFORE the stack is stopped, so a failure here is non-disruptive.

avail_kb=$(df -Pk "$BACKUP_DIR" | awk 'NR==2 {print $4}')
free_bytes=$((avail_kb * 1024))

# Worst case = current uncompressed volume usage (gzip can only make this
# smaller). Measured live; the mount is read-only so it is safe while running.
echo "Măsor volumele..."
worst_bytes=0
for vol in "${VOLUMES[@]}"; do
    full_name="${PROJECT}_${vol}"
    vol_kb=$(docker run --rm -v "${full_name}:/data:ro" alpine du -sk /data 2>/dev/null | tail -1 | awk '{print $1}')
    vol_kb=${vol_kb:-0}
    echo "  ${full_name}: $(human $((vol_kb * 1024))) necomprimat"
    worst_bytes=$((worst_bytes + vol_kb * 1024))
done

# Likely size = the most recent existing backup, if any. Real data is usually
# far smaller than the uncompressed figure once gzip'd, so this is the more
# realistic expectation when previous backups exist.
# The trailing `|| true` is required: with `set -euo pipefail` a grep that
# matches nothing (no previous backup) returns 1, which would otherwise abort
# the whole script here, silently, before the stack is even touched.
last_dir=$(ls -1d "${BACKUP_DIR}"/*/ 2>/dev/null \
    | grep -E "/[0-9]{8}-[0-9]{6}/$" \
    | grep -v "/${TIMESTAMP}/$" \
    | sort | tail -1) || true
likely_bytes=0
if [ -n "$last_dir" ]; then
    last_kb=$(du -sk "$last_dir" 2>/dev/null | awk '{print $1}')
    likely_bytes=$(( ${last_kb:-0} * 1024 ))
fi

required_bytes=$(awk -v w="$worst_bytes" -v m="$SAFETY_MARGIN" 'BEGIN{printf "%d", w * m}')

echo
echo "Spațiul pe disc:"
echo "  Liber pe $(df -P "$BACKUP_DIR" | awk 'NR==2{print $6}'):          $(human "$free_bytes")"
echo "  Cel mai rău caz (necomprimat):  $(human "$worst_bytes")"
if [ "$likely_bytes" -gt 0 ]; then
    echo "  Probabil (ultimul backup):      $(human "$likely_bytes")"
else
    echo "  Probabil:                       necunoscut (niciun backup anterior)"
fi
echo "  Necesar (cel mai rău caz + 10%): $(human "$required_bytes")"

if [ "$free_bytes" -ge "$required_bytes" ]; then
    echo "  -> Spațiu suficient."
elif [ "$likely_bytes" -gt 0 ] && [ "$free_bytes" -ge $((likely_bytes * 3 / 2)) ]; then
    echo "  -> ATENȚIE: nu ajunge pentru cel mai rău caz, dar depășește cu mult ultimul"
    echo "     backup. Comprimat ar trebui să încapă; verificarea arhivelor de la final"
    echo "     prinde o arhivă trunchiată."
else
    echo "  -> EROARE: nu este destul spațiu liber pentru un backup sigur."
    echo "     Eliberați spațiu (de exemplu ștergeți backup-uri vechi din ${BACKUP_DIR}/)"
    echo "     și încercați din nou. ECC NU a fost oprit."
    rmdir "$RUN_DIR" 2>/dev/null || true
    exit 1
fi
echo

# --- Capture the stack configuration alongside the volume data --------------
# So a restore knows exactly which compose file, env files and image versions
# produced this backup. Done BEFORE stopping the stack so the container JSON
# reflects the live, running state. These are tiny text files; their size is
# negligible next to the volume archives, so they are not part of the disk
# check above.
CONFIG_DIR="${RUN_DIR}/config"
mkdir -p "$CONFIG_DIR"
echo "Salvez configurația -> ${CONFIG_DIR}/"

# Compose file + the env files it references (root .env holds the image
# versions; docker/env/* hold the per-service config).
cp docker-compose.yml "$CONFIG_DIR/"
[ -f .env ] && cp .env "$CONFIG_DIR/"
[ -d docker ] && cp -a docker "$CONFIG_DIR/"

# Which image (and thus version) each container is actually running, plus the
# fully-resolved compose config. `|| true` so a docker hiccup here never aborts
# the backup itself.
docker compose ps -a --format json >"${CONFIG_DIR}/containers-${TIMESTAMP}.json" 2>/dev/null || true
docker compose config --format json >"${CONFIG_DIR}/compose-config-${TIMESTAMP}.json" 2>/dev/null || true

# The ECC's version and the image each container runs, for a person and for
# update.sh (rollback) and restore.sh. Names, ids and versions only.
ECC_VERSION_NOW=$(ctr_version "$PREPARE_SVC" || true)
{
    echo "BACKUP_TIMESTAMP=${TIMESTAMP}"
    echo "PROJECT=${PROJECT}"
    echo "ECC_VERSION=${ECC_VERSION_NOW}"
    echo "PACKAGE_COMMIT=$(git -c safe.directory="$PWD" rev-parse --short HEAD 2>/dev/null || true)"
    echo "HOST=$(hostname 2>/dev/null || true)"
} >"${CONFIG_DIR}/ecc-info.env"
for svc in "${ALL_SVCS[@]}"; do
    printf '%s\t%s\t%s\t%s\n' "$svc" \
        "$(ctr_field "$svc" '{{.Config.Image}}' || true)" \
        "$(ctr_field "$svc" '{{.Image}}' || true)" \
        "$(ctr_version "$svc" || true)"
done >"${CONFIG_DIR}/images.tsv"
echo "  OK: docker-compose.yml, .env, docker/, containerele, configurația compose, ecc-info.env, images.tsv"
echo

# If we error out after stopping the stack (disk fills mid-write, validation
# fails, etc.), make a best effort to bring it back up rather than leaving the
# service down; if we error out before that, take it out of maintenance.
STACK_STOPPED=0
MAINT_SET=0
DONE=0
restart_on_failure() {
    [ "$DONE" = 1 ] && return
    if [ "$STACK_STOPPED" = "1" ]; then
        echo "A apărut o eroare după oprirea ECC; îl pornesc din nou, neschimbat..."
        if stack_start_in_maintenance start && maint_finish; then
            echo "ECC rulează din nou, neschimbat."
        else
            echo "ATENȚIE: ECC nu a pornit curat. Verificați cu: sudo ./bin/diag.sh"
        fi
    elif [ "$MAINT_SET" = "1" ]; then
        echo "A apărut o eroare; scot ECC din mentenanță..."
        maint_off || echo "ATENȚIE: ECC a rămas în mentenanță. Ieșire: sudo ./bin/update.sh maintenance off"
    fi
    ecc_log "backup ${TIMESTAMP}: EȘUAT (${RUN_DIR})"
}
trap restart_on_failure EXIT

# Maintenance first: new requests get 503 and the background services (receipts
# to SFS, SMS, e-mail) finish the item they work on, so nothing is cut in the
# middle and nothing is accepted after the snapshot.
WAS_RUNNING=0
WAS_MAINT=$(maint_state)
if ecc_any_running; then
    WAS_RUNNING=1
    echo "ECC intră în mentenanță..."
    if maint_on; then
        MAINT_SET=1
        maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" ||
            echo "  Continui: la oprire fiecare serviciu mai are 60 s să termine."
    else
        echo "ATENȚIE: nu am putut pune ECC în mentenanță; îl opresc direct."
    fi
fi

echo "Opresc ECC pentru o copie consistentă..."
STACK_STOPPED=1
if ! stack_stop; then
    echo "EROARE: unele containere rulează încă după oprire."
    echo "Opresc backup-ul, ca să nu iasă o copie inconsistentă."
    exit 1
fi
echo "Toate containerele sunt oprite."

for vol in "${VOLUMES[@]}"; do
    full_name="${PROJECT}_${vol}"
    archive="${vol}-${TIMESTAMP}.tar.gz"
    echo "Arhivez volumul ${full_name} -> ${RUN_DIR}/${archive}"
    # The archive belongs to whoever runs the script (root with sudo), not to the container's root.
    docker run --rm \
        -v "${full_name}:/data:ro" \
        -v "${RUN_DIR_ABS}:/backup" \
        alpine \
        sh -c 'tar czf "/backup/$1" -C /data . && chown "$2" "/backup/$1"' _ "$archive" "$(id -u):$(id -g)"

    # Validate the freshly written archive (gzip CRC + a full tar read) using
    # the same image, so a truncated or corrupt file -- e.g. from a disk that
    # filled up mid-write -- is caught now rather than at restore time.
    echo "Verific ${archive}..."
    if ! archive_ok "$RUN_DIR_ABS" "$archive"; then
        echo "EROARE: arhiva nu a trecut verificarea: ${RUN_DIR}/${archive}"
        echo "Arhiva greșită rămâne pe loc, pentru analiză."
        exit 1
    fi
    echo "  OK: ${archive}"
done
SIZE=$(du -sh "$RUN_DIR" 2>/dev/null | cut -f1)

if [ "$LEAVE_STOPPED" = 1 ]; then
    DONE=1
    ecc_log "backup ${TIMESTAMP}: OK, ECC ${ECC_VERSION_NOW:-?}, ${SIZE}, ${RUN_DIR_ABS} (ECC lăsat oprit)"
    echo "Gata. Arhivele sunt în ${RUN_DIR}/ (ECC rămâne oprit, cum s-a cerut)."
    ls -lh "$RUN_DIR"
    exit 0
fi

if [ "$WAS_RUNNING" = 1 ]; then
    echo "Pornesc ECC (în mentenanță până trec verificările)..."
    if ! stack_start_in_maintenance start; then
        DONE=1
        ecc_log "backup ${TIMESTAMP}: OK, ${SIZE}, ${RUN_DIR_ABS}; pornirea după backup a EȘUAT"
        echo "EROARE: arhivele sunt scrise și verificate, dar ECC nu a pornit curat."
        echo "        Rămâne în mentenanță. Verificați cu: sudo ./bin/diag.sh"
        echo "        Arhivele: ${RUN_DIR}/"
        exit 1
    fi
    if [ "$WAS_MAINT" = on ]; then
        echo "ECC era în mentenanță înainte de backup; rămâne în mentenanță."
        echo "Ieșire: sudo ./bin/update.sh maintenance off"
    elif ! maint_finish; then
        DONE=1
        ecc_log "backup ${TIMESTAMP}: OK, ${SIZE}, ${RUN_DIR_ABS}; verificarea după pornire a EȘUAT"
        echo "EROARE: arhivele sunt scrise și verificate, dar ECC nu a trecut verificările"
        echo "        după pornire. Verificați cu: sudo ./bin/diag.sh   Arhivele: ${RUN_DIR}/"
        exit 1
    fi
else
    echo "ECC nu rula înainte de backup; rămâne oprit."
fi
STACK_STOPPED=0
DONE=1

ecc_log "backup ${TIMESTAMP}: OK, ECC ${ECC_VERSION_NOW:-?}, ${SIZE}, ${RUN_DIR_ABS}"
echo "Gata. Arhivele sunt în ${RUN_DIR}/"
ls -lh "$RUN_DIR"
