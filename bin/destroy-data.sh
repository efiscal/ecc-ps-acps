#!/bin/bash
#
# Removes the containers AND the volumes: the database and the licence are gone for good.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
    ui_help destroy-data <<'EOF'
Usage: ./bin/destroy-data.sh [--lang xx]

Removes the ECC containers AND the volumes: the database and the licence are
deleted for good. Make a backup first: sudo ./bin/backup.sh
EOF
}

# Every argument is read before anything is done: --help anywhere only shows the help, and an
# unknown argument (a typo) stops here. Before the languages, ANY argument (even --help) deleted
# the data at once; `--lang ro --help` must never do that.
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

spin_run 'Removing the containers and the volumes (the database and the licence)...' -- docker compose down -v
