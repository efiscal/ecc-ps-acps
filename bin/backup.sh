#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
# shellcheck source=_ecc.sh
source "$CURRENT_SCRIPT_PATH/_ecc.sh"

# Backup the named docker volumes (app + db) into ./backups as tar.gz archives.
# The ECC is put in maintenance first (the API answers 503, the background
# services finish what they are doing), then the stack is stopped so
# CockroachDB's data directory is in a consistent state, then started again,
# checked, and taken out of maintenance once the archives are written.
# Its messages come from _ui.sh: the chosen language, each line with the local time.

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
    ui_help backup <<'EOF'
Usage: sudo ./bin/backup.sh [-d|--dir FOLDER] [--leave-stopped] [--lang xx]

Saves the Docker volumes (app, db) and the configuration in tar.gz archives, in a
subfolder named by the date and time. First ECC enters maintenance (new requests
get 503, the background services finish their work), then it is stopped, so the
database is saved in a consistent state. After the archives it is started again,
checked and taken out of maintenance. The free space is checked before, and each
archive is checked after it is written.

Options:
  -d, --dir FOLDER   where the backup is written (default ./backups or the variable
                     BACKUP_DIR); an absolute path or one outside the package works
  --leave-stopped    does not start ECC after the backup (used by update.sh and
                     restore.sh; start it later with ./bin/start.sh)
  --lang xx          language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh)
  -h, --help         this help
EOF
}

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
        --leave-stopped)
            LEAVE_STOPPED=1
            shift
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
        *)
            bad 'Unknown argument: %s' "$1"
            usage
            exit 1
            ;;
    esac
done

ecc_lock
ecc_roles || die 'Cannot read the services from docker-compose.yml (docker compose config).'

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
    spin_start 'Pulling the alpine image (used for the archives)...'
    if ! docker pull -q alpine >/dev/null 2>&1; then
        spin_stop bad 'The alpine image is missing and cannot be pulled from Docker Hub.'
        info 'The backup did not start; ECC was not stopped.'
        exit 1
    fi
    spin_stop ok 'The alpine image is pulled.'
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
spin_start 'Measuring the volumes...'
worst_bytes=0
measured=()
for vol in "${VOLUMES[@]}"; do
    full_name="${PROJECT}_${vol}"
    spin_text 'Measuring the volume %s...' "$full_name"
    vol_kb=$(docker run --rm -v "${full_name}:/data:ro" alpine du -sk /data 2>/dev/null | tail -1 | awk '{print $1}')
    vol_kb=${vol_kb:-0}
    measured+=("$full_name" "$(human $((vol_kb * 1024)))")
    worst_bytes=$((worst_bytes + vol_kb * 1024))
done
spin_stop ok 'The volumes are measured.'
for ((i = 0; i < ${#measured[@]}; i += 2)); do
    item '%s: %s uncompressed' "${measured[i]}" "${measured[i + 1]}"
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
    likely_bytes=$((${last_kb:-0} * 1024))
fi

required_bytes=$(awk -v w="$worst_bytes" -v m="$SAFETY_MARGIN" 'BEGIN{printf "%d", w * m}')

say 'Disk space:'
item 'Free on %s: %s' "$(df -P "$BACKUP_DIR" | awk 'NR==2{print $6}')" "$(human "$free_bytes")"
item 'Worst case (uncompressed): %s' "$(human "$worst_bytes")"
if [ "$likely_bytes" -gt 0 ]; then
    item 'Likely (the last backup): %s' "$(human "$likely_bytes")"
else
    item 'Likely: unknown (no earlier backup)'
fi
item 'Needed (the worst case + 10%%): %s' "$(human "$required_bytes")"

if [ "$free_bytes" -ge "$required_bytes" ]; then
    ok 'Enough space.'
elif [ "$likely_bytes" -gt 0 ] && [ "$free_bytes" -ge $((likely_bytes * 3 / 2)) ]; then
    warn 'Not enough for the worst case, but much more than the last backup. Compressed it should fit; the check of the archives at the end catches a truncated one.'
else
    bad 'Not enough free space for a safe backup.'
    item 'Free some space (for example delete old backups from %s/) and try again. ECC was NOT stopped.' "$BACKUP_DIR"
    rmdir "$RUN_DIR" 2>/dev/null || true
    exit 1
fi

# --- Capture the stack configuration alongside the volume data --------------
# So a restore knows exactly which compose file, env files and image versions
# produced this backup. Done BEFORE stopping the stack so the container JSON
# reflects the live, running state. These are tiny text files; their size is
# negligible next to the volume archives, so they are not part of the disk
# check above.
CONFIG_DIR="${RUN_DIR}/config"
mkdir -p "$CONFIG_DIR"
# A live line: the docker calls below take 5-10 s.
spin_start 'Saving the configuration -> %s/' "$CONFIG_DIR"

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
ECC_VERSION_NOW=$(running_version)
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
spin_stop ok 'Saved: docker-compose.yml, .env, docker/, the containers, the compose configuration, ecc-info.env, images.tsv'

# If we error out after stopping the stack (disk fills mid-write, validation
# fails, etc.), make a best effort to bring it back up rather than leaving the
# service down; if we error out before that, take it out of maintenance.
STACK_STOPPED=0
MAINT_SET=0
DONE=0
restart_on_failure() {
    [ "$DONE" = 1 ] && return
    _ui_spin_kill
    if [ "$STACK_STOPPED" = "1" ]; then
        warn 'An error after ECC was stopped: starting it again, unchanged...'
        if stack_start_in_maintenance start && maint_finish; then
            ok 'ECC runs again, unchanged.'
        else
            bad 'ECC did not start cleanly. Check it with: sudo ./bin/diag.sh'
        fi
    elif [ "$MAINT_SET" = "1" ]; then
        warn 'An error: taking ECC out of maintenance...'
        maint_off || bad 'ECC stayed in maintenance. To end it: sudo ./bin/update.sh maintenance off'
    fi
    ecc_log "backup ${TIMESTAMP}: FAILED (${RUN_DIR})"
}
trap restart_on_failure EXIT

# Maintenance first: new requests get 503 and the background services (receipts
# to SFS, SMS, e-mail) finish the item they work on, so nothing is cut in the
# middle and nothing is accepted after the snapshot.
WAS_RUNNING=0
WAS_MAINT=$(maint_state)
if ecc_any_running; then
    WAS_RUNNING=1
    if maint_on; then
        MAINT_SET=1
        maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" ||
            info 'Going on: at the stop each service still has 60 s to finish.'
    else
        warn 'Could not put ECC into maintenance; stopping it directly.'
    fi
fi

say 'Stopping ECC, so the copy is consistent...'
STACK_STOPPED=1
if ! stack_stop; then
    bad 'The backup stops here, so it does not make an inconsistent copy.'
    exit 1
fi

# Archives one volume with a live line that shows how much is written so far.
archive_volume() {
    local full_name=$1 archive=$2 pid rc=0 size
    spin_start 'Archiving the volume %s -> %s/%s...' "$full_name" "$RUN_DIR" "$archive"
    # The archive belongs to whoever runs the script (root with sudo), not to the container's root.
    docker run --rm \
        -v "${full_name}:/data:ro" \
        -v "${RUN_DIR_ABS}:/backup" \
        alpine \
        sh -c 'tar czf "/backup/$1" -C /data . && chown "$2" "/backup/$1"' _ "$archive" "$(id -u):$(id -g)" \
        >"${RUN_DIR_ABS}/.archive.log" 2>&1 </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        size=$(stat -c %s "${RUN_DIR_ABS}/${archive}" 2>/dev/null) || size=0
        spin_text 'Archiving the volume %s: %s written...' "$full_name" "$(human "$size")"
        sleep 1
    done
    wait "$pid" || rc=$?
    size=$(stat -c %s "${RUN_DIR_ABS}/${archive}" 2>/dev/null) || size=0
    if [ "$rc" = 0 ]; then
        spin_stop ok 'Archived %s: %s' "$full_name" "$(human "$size")"
    else
        spin_stop bad 'Archiving %s failed (code %s).' "$full_name" "$rc"
        tail -n 5 "${RUN_DIR_ABS}/.archive.log" | indent
    fi
    rm -f "${RUN_DIR_ABS}/.archive.log"
    return "$rc"
}

for vol in "${VOLUMES[@]}"; do
    full_name="${PROJECT}_${vol}"
    archive="${vol}-${TIMESTAMP}.tar.gz"
    archive_volume "$full_name" "$archive" || exit 1

    # Validate the freshly written archive (gzip CRC + a full tar read) using
    # the same image, so a truncated or corrupt file -- e.g. from a disk that
    # filled up mid-write -- is caught now rather than at restore time.
    if ! spin_run 'Checking %s (gzip and tar)...' "$archive" -- archive_ok "$RUN_DIR_ABS" "$archive"; then
        bad 'The archive did not pass the check: %s/%s' "$RUN_DIR" "$archive"
        item 'The bad archive stays where it is, for analysis.'
        exit 1
    fi
done
SIZE=$(du -sh "$RUN_DIR" 2>/dev/null | cut -f1)

if [ "$LEAVE_STOPPED" = 1 ]; then
    DONE=1
    ecc_log "backup ${TIMESTAMP}: OK, ECC ${ECC_VERSION_NOW:-?}, ${SIZE}, ${RUN_DIR_ABS} (ECC left stopped)"
    ok 'Done in %s. The archives are in %s/ (ECC stays stopped, as asked).' "$(ui_elapsed)" "$RUN_DIR"
    ls -lh "$RUN_DIR" | indent
    exit 0
fi

if [ "$WAS_RUNNING" = 1 ]; then
    say 'Starting ECC (in maintenance until the checks pass)...'
    if ! stack_start_in_maintenance start; then
        DONE=1
        ecc_log "backup ${TIMESTAMP}: OK, ${SIZE}, ${RUN_DIR_ABS}; the start after the backup FAILED"
        bad 'The archives are written and checked, but ECC did not start cleanly.'
        item 'It stays in maintenance. Check it with: sudo ./bin/diag.sh'
        item 'The archives: %s/' "$RUN_DIR"
        exit 1
    fi
    if [ "$WAS_MAINT" = on ]; then
        info 'ECC was in maintenance before the backup; it stays in maintenance.'
        item 'To end it: sudo ./bin/update.sh maintenance off'
    elif ! maint_finish; then
        DONE=1
        ecc_log "backup ${TIMESTAMP}: OK, ${SIZE}, ${RUN_DIR_ABS}; the checks after the start FAILED"
        bad 'The archives are written and checked, but ECC did not pass the checks after the start.'
        item 'Check it with: sudo ./bin/diag.sh   The archives: %s/' "$RUN_DIR"
        exit 1
    fi
else
    info 'ECC did not run before the backup; it stays stopped.'
fi
STACK_STOPPED=0
DONE=1

ecc_log "backup ${TIMESTAMP}: OK, ECC ${ECC_VERSION_NOW:-?}, ${SIZE}, ${RUN_DIR_ABS}"
ok 'Done in %s. The archives are in %s/' "$(ui_elapsed)" "$RUN_DIR"
ls -lh "$RUN_DIR" | indent
