#!/bin/bash
#
# Stops ECC (bin/stop.sh), then starts it (bin/start.sh); both get the options given here
# (-n/--no-check, --lang xx).

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
    ui_help restart <<'EOF'
Usage: ./bin/restart.sh [-n|--no-check] [--lang xx] [-h|--help]

Stops ECC as ./bin/stop.sh does, then starts it as ./bin/start.sh does. The
containers, the volumes and the data stay.

Options:
  -n, --no-check   Passed to ./bin/start.sh: skip the image check and pull.
  --lang xx        Language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh).
  -h, --help       Show this help and exit.
EOF
}

# Every argument is read before ECC is stopped: --help only shows this help, and an unknown
# argument stops here, not once ECC is already down.
ARGS=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        --lang)
            shift
            [ $# -gt 0 ] && shift
            ;;
        --lang=* | -n | --no-check) shift ;;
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

# ECC is started even when the stop failed, as before: a restart has to end with ECC running.
bash "$CURRENT_SCRIPT_PATH/stop.sh" ${ARGS[@]+"${ARGS[@]}"} || true
bash "$CURRENT_SCRIPT_PATH/start.sh" ${ARGS[@]+"${ARGS[@]}"}
