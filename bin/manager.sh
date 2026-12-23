#!/bin/bash
#
# ECC Manager: the terminal interface of this ECC (like mc): its state at the top, this package's
# scripts in a menu, the services, their logs, the backups and the history. Run it from this folder,
# as root:
#
#     sudo ./bin/manager.sh            # the interface (needs a terminal)
#     sudo ./bin/manager.sh status     # the state once, as text (--json for a program)
#     ./bin/manager.sh help            # the usage; downloads and changes nothing
#
# It downloads the tool ecc-manager from the ECC's own registry (REGISTRY_DOMAIN in .env; the image
# efiscal/md/sp:manager holds only the static binary), installs it as /usr/local/bin/ecc-manager
# and runs it on this host, in this folder. The tool drives the host's Docker and runs this
# package's scripts in the terminal, so it runs on the host, not in a container. By itself it only
# reads; every change is one of this package's scripts, with that script's own questions.
#
# Like diag.sh it does not use _common.sh: it has to work when the stack is broken (no .env, no jq,
# a compose file that does not parse), which is when it is needed most. Its own lines come from
# _ui.sh (the chosen language, the local time) and go to stderr; ecc-manager gets the language in
# ECC_LANG and this folder in ECC_DIR.
#
# Every argument is checked before anything is downloaded: a typo stops here, with code 64.
#
# Optional environment: ECC_MANAGER_IMAGE pins an image (for example
# reg.efiscal.cloud/efiscal/md/sp:manager-0.1.0); ECC_MANAGER_DIR installs somewhere else than
# /usr/local/bin.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
# shellcheck source=_ui.sh
source "$ROOT/bin/_ui.sh"
BIN_DIR="${ECC_MANAGER_DIR:-/usr/local/bin}"
BIN="$BIN_DIR/ecc-manager"

# REGISTRY_DOMAIN from .env, read in a subshell so that nothing else of .env reaches this script.
REGISTRY=""
if [ -f "$ROOT/.env" ]; then
    REGISTRY=$(set +u; set -a; . "$ROOT/.env" >/dev/null 2>&1; printf '%s' "${REGISTRY_DOMAIN:-}") || REGISTRY=""
fi
REGISTRY=${REGISTRY//$'\r'/}
REGISTRY=${REGISTRY:-reg.efiscal.cloud}
IMAGE="${ECC_MANAGER_IMAGE:-$REGISTRY/efiscal/md/sp:manager}"

usage() {
    ui_help manager <<'EOF'
Usage: sudo ./bin/manager.sh [status|help|version] [options]

ECC Manager, the terminal interface of this ECC: its state at the top, this
package's commands in a menu (start, stop, backup, update, diagnosis...), the
services, their logs, the backups and the history. It downloads the tool
ecc-manager from the registry in .env (REGISTRY_DOMAIN), installs it as
/usr/local/bin/ecc-manager and runs it on this server, in this folder.
By itself it only reads; each change is one of this package's scripts, run in
the terminal with its own questions.

  sudo ./bin/manager.sh             the interface: arrows and Enter, ? for the
                                    keys, q to quit
  sudo ./bin/manager.sh status      the state once, as text (--json for a
                                    program)
  ./bin/manager.sh help             this text (downloads and changes nothing)

Options:
  --no-pull      downloads nothing; runs the ecc-manager already installed
  --lang xx      language of the messages: en, ro, ru, uk (the saved one:
                 ./bin/lang.sh)
  --refresh N    reads the state again every N seconds (default 10)
  --ascii        plain characters, for a console without UTF-8

Exit codes: 0 all good (status: every service runs), 1 not every service runs,
3 Docker or the ECC was not found (or ecc-manager could not be downloaded),
64 wrong arguments or no terminal.
EOF
}

# The arguments ecc-manager takes (main.rs, `parse`), checked here before anything is downloaded.
# --lang was read by _ui.sh; ecc-manager gets the language in ECC_LANG, not as an argument.
want_help=0
no_pull=0
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        help | -h | --help) want_help=1 ;;
        --no-pull) no_pull=1 ;;
        --lang)
            shift
            [ $# -gt 0 ] || break
            ;;
        --lang=*) ;;
        status | version | ui | --json | --ascii | -V | --version) args+=("$1") ;;
        --refresh)
            if [ $# -lt 2 ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                bad 'Unknown argument: %s' "$1 ${2:-}"
                usage
                exit 64
            fi
            args+=("$1" "$2")
            shift
            ;;
        -d | --dir)
            if [ $# -lt 2 ]; then
                bad 'Unknown argument: %s' "$1"
                usage
                exit 64
            fi
            args+=("$1" "$2")
            shift
            ;;
        *)
            bad 'Unknown argument: %s' "$1"
            usage
            exit 64
            ;;
    esac
    shift
done

if [ "$want_help" = 1 ]; then
    usage
    if [ -x "$BIN" ]; then
        printf '\n--- %s help ---\n' "$BIN"
        ECC_DIR="$ROOT" "$BIN" help || true
    fi
    exit 0
fi

if ! command -v docker >/dev/null 2>&1; then
    die_code 3 'The docker command does not exist on this server.'
fi
# Not root and Docker does not answer (its socket is root's): say so here, before a download that
# could not be installed and an interface that could only show the same.
if [ "$(id -u)" != 0 ] && ! docker info >/dev/null 2>&1; then
    bad 'Docker does not answer. Run it with sudo: %s' "sudo $0"
    exit 3
fi

# A copy already installed: a registry that does not answer delays the interface by at most 30 s
# before that copy runs. The first download may take longer.
if [ -x "$BIN" ]; then
    PULL_TIMEOUT=30
else
    PULL_TIMEOUT=180
fi

CID=""
TMP=""
cleanup() {
    _ui_spin_kill >&2
    if [ -n "$CID" ]; then docker rm -f "$CID" >/dev/null 2>&1 || true; fi
    if [ -n "$TMP" ]; then rm -f "$TMP"; fi
    CID=""
    TMP=""
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Pulls the image and replaces $BIN with its /ecc-manager, through a file in the same folder and a
# rename, so a copy that runs meanwhile (another terminal) is never overwritten. Changes nothing
# when a step fails. Its lines go to stderr.
update_tool() {
    local out
    if ! mkdir -p "$BIN_DIR" 2>/dev/null || [ ! -w "$BIN_DIR" ]; then
        bad 'Cannot write in %s. Run it with sudo: %s' "$BIN_DIR" "sudo $0"
        return 1
    fi
    spin_start 'Pulling ecc-manager: %s...' "$IMAGE"
    if ! out=$(timeout "$PULL_TIMEOUT" docker pull "$IMAGE" 2>&1 </dev/null); then
        spin_stop bad 'The pull failed (the registry does not answer or Docker is not running):'
        printf '%s\n' "$out" | tail -n 5 | indent
        info 'Check that this server reaches %s (%s).' "$REGISTRY" "docker pull ${IMAGE}"
        return 1
    fi
    spin_stop ok 'Pulled: %s' "$IMAGE"
    if ! out=$(docker create "$IMAGE" 2>&1); then
        bad 'Cannot create the container from %s: %s' "$IMAGE" "$out"
        return 1
    fi
    CID=$out
    if ! TMP=$(mktemp "$BIN_DIR/.ecc-manager.XXXXXX"); then
        TMP=""
        bad 'Cannot create a file in %s.' "$BIN_DIR"
        return 1
    fi
    if ! docker cp "$CID:/ecc-manager" "$TMP" >/dev/null 2>&1; then
        bad 'Cannot copy /ecc-manager from %s.' "$IMAGE"
        return 1
    fi
    docker rm "$CID" >/dev/null 2>&1 || true
    CID=""
    chmod 0755 "$TMP"
    # It must run on this processor before it replaces the copy already installed.
    if ! "$TMP" version >/dev/null 2>&1; then
        bad 'The ecc-manager pulled does not run on this server (processor %s).' "$(uname -m)"
        return 1
    fi
    if ! mv -f "$TMP" "$BIN"; then
        bad 'Cannot replace %s.' "$BIN"
        return 1
    fi
    TMP=""
    ok 'Installed: %s (%s)' "$BIN" "$("$BIN" version 2>/dev/null)"
}

if [ "$no_pull" = 1 ]; then
    if [ ! -x "$BIN" ]; then
        die_code 3 '%s is not installed yet; run it without --no-pull.' "$BIN"
    fi
elif ! update_tool >&2; then
    cleanup
    if [ ! -x "$BIN" ]; then
        exit 3
    fi
    warn 'Running the ecc-manager already installed (%s).' "$("$BIN" version 2>/dev/null || echo "$BIN")" >&2
fi

cleanup
trap - EXIT INT TERM

# The interface takes the terminal over. Its name in its own hints (exec -a) is this script's, so a
# hint to run it with sudo shows the command the person typed.
export ECC_DIR="$ROOT"
exec -a "$0" "$BIN" ${args[@]+"${args[@]}"}
