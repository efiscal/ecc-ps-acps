#!/bin/bash
#
# Removes the containers and keeps the volumes (the database and the licence). ECC is stopped
# first the same way as by stop.sh, so the database closes its files cleanly.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
# shellcheck source=_ecc.sh
source "$CURRENT_SCRIPT_PATH/_ecc.sh"

usage() {
    ui_help destroy <<'EOF'
Usage: ./bin/destroy.sh [--lang xx]

Removes the ECC containers and keeps the volumes: the database and the licence
stay. ECC is stopped cleanly first (as by ./bin/stop.sh). ./bin/start.sh creates
the containers again.
EOF
}

# Every argument is read before anything is done: --help anywhere only shows the help, and an
# unknown argument (a typo) stops here, before ECC is touched.
while [ $# -gt 0 ]; do
    case "$1" in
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
            exit 64
            ;;
    esac
done

ecc_roles || die 'Cannot read the services from docker-compose.yml (docker compose config).'
stack_stop || true
spin_run 'Removing the containers (the volumes and the data stay)...' -- docker compose down
