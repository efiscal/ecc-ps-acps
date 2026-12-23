#!/bin/bash
#
# Stops ECC and keeps everything (containers, volumes, data): the ECC services first, then the
# database, which closes its files cleanly (db_stop_clean in _ecc.sh), then Redis and the proxy.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
# shellcheck source=_ecc.sh
source "$CURRENT_SCRIPT_PATH/_ecc.sh"

usage() {
    ui_help stop <<'EOF'
Usage: ./bin/stop.sh [--lang xx] [-h|--help]

Stops ECC and keeps everything: the containers, the volumes, the data. The ECC
services stop first, then the database (CockroachDB closes its files cleanly),
Redis and the proxy. Start it again with ./bin/start.sh.

Options:
  --lang xx    Language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh).
  -h, --help   Show this help and exit.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --lang)
            shift
            [ $# -gt 0 ] && shift
            ;;
        --lang=* | -n | --no-check) shift ;; # -n: restart.sh passes start.sh's options too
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
stack_stop || exit 1
