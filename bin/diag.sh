#!/bin/bash
#
# Diagnostic for this ECC (read-only): why core-prepare stays on «Waiting» or keeps restarting,
# why the services stay «Created». Run it from this folder, as root:
#
#     sudo ./bin/diag.sh            # the check and its verdict (the same as `check`)
#     sudo ./bin/diag.sh watch      # follows core-prepare live until it exits
#     sudo ./bin/diag.sh report     # the check plus logs and metrics, in a file for support
#     ./bin/diag.sh help            # the usage; downloads and changes nothing
#
# It downloads the tool ecc-diag from the ECC's own registry (REGISTRY_DOMAIN in .env; the image
# efiscal/md/sp:diag holds only the static binary), installs it as /usr/local/bin/ecc-diag and
# runs it on this host. The tool reads the host's Docker, /proc and /sys, so it runs on the host,
# not in a container. It only reads: it never starts, stops, changes or deletes anything of the
# ECC; the only file it writes is the report, with `report`.
#
# Unlike the other scripts it does not use _common.sh: it has to work when the stack is broken
# (no .env, no jq, a compose file that does not parse). Its own lines come from _ui.sh (the chosen
# language, the local time) and go to stderr, so ecc-diag's output (--json) stays clean on stdout;
# ecc-diag gets the language in ECC_LANG.
#
# Optional environment: ECC_DIAG_IMAGE pins an image (for example
# reg.efiscal.cloud/efiscal/md/sp:diag-0.1.0); ECC_DIAG_DIR installs somewhere else than
# /usr/local/bin.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
# shellcheck source=_ui.sh
source "$ROOT/bin/_ui.sh"
BIN_DIR="${ECC_DIAG_DIR:-/usr/local/bin}"
BIN="$BIN_DIR/ecc-diag"
PULL_TIMEOUT=180

# REGISTRY_DOMAIN from .env, read in a subshell so that nothing else of .env reaches this script.
REGISTRY=""
if [ -f "$ROOT/.env" ]; then
    REGISTRY=$(set +u; set -a; . "$ROOT/.env" >/dev/null 2>&1; printf '%s' "${REGISTRY_DOMAIN:-}") || REGISTRY=""
fi
REGISTRY=${REGISTRY//$'\r'/}
REGISTRY=${REGISTRY:-reg.efiscal.cloud}
IMAGE="${ECC_DIAG_IMAGE:-$REGISTRY/efiscal/md/sp:diag}"

usage() {
    ui_help diag <<'EOF'
Usage: sudo ./bin/diag.sh [check|watch|report] [options]

Diagnosis of this ECC: why core-prepare stays on «Waiting» or keeps restarting, why
the services stay «Created». It downloads the tool ecc-diag from the registry in .env
(REGISTRY_DOMAIN), installs it as /usr/local/bin/ecc-diag and runs it on this server.
The tool only reads: it does not start, stop or change anything of ECC.

  sudo ./bin/diag.sh             the check and its verdict (a few seconds)
  sudo ./bin/diag.sh watch       follows the start live, to the end (Ctrl+C stops only the
                                 watching)
  sudo ./bin/diag.sh report      the check, plus logs and metrics, in a file for support
  ./bin/diag.sh help             this text (downloads and changes nothing)

Options:
  --no-pull      downloads nothing; runs the ecc-diag already installed
  --lang xx      language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh)
  -p NAME        the ECC to check, by its compose project name (by default the
                 ECC of this folder; README: «Several ECCs on one server»)
  the others go to ecc-diag: --offline, --json, -o FILE, -v ...

Everything the diagnosis shows is also saved in a file, to open and copy as needed:
  /tmp/ecc-diag-<server>-<date-time>.log   (the path is shown at the end; ECC_DIAG_LOG=0
  leaves the file out)

The report and the file hold no passwords; send them to support@fiscalpartner.md.
Exit codes: 0 all good, 1 warnings, 2 problems, 3 Docker or the ECC was not found (or
ecc-diag could not be downloaded), 64 wrong arguments.
EOF
}

want_help=0
no_pull=0
args=()
skip=0
for a in "$@"; do
    # --lang was read by _ui.sh; ecc-diag gets the language in ECC_LANG, not as an argument.
    if [ "$skip" = 1 ]; then
        skip=0
        continue
    fi
    case "$a" in
        help | -h | --help) want_help=1 ;;
        --no-pull)
            no_pull=1
            continue
            ;;
        --lang)
            skip=1
            continue
            ;;
        --lang=*) continue ;;
    esac
    args+=("$a")
done

if [ "$want_help" = 1 ]; then
    usage
    if [ -x "$BIN" ]; then
        printf '\n--- %s help ---\n' "$BIN"
        "$BIN" help || true
    fi
    exit 0
fi

# No argument: the check (ecc-diag alone would print its help).
if [ "${#args[@]}" -eq 0 ]; then
    args=(check)
fi

if ! command -v docker >/dev/null 2>&1; then
    die_code 3 'The docker command does not exist on this server.'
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

# Pulls the image and replaces $BIN with its /ecc-diag, through a file in the same folder and a
# rename, so a copy that runs meanwhile (watch) is never overwritten. Changes nothing when a step
# fails. Its lines go to stderr.
update_tool() {
    local out
    if ! mkdir -p "$BIN_DIR" 2>/dev/null || [ ! -w "$BIN_DIR" ]; then
        bad 'Cannot write in %s. Run it with sudo: %s' "$BIN_DIR" 'sudo ./bin/diag.sh'
        return 1
    fi
    spin_start 'Pulling ecc-diag: %s...' "$IMAGE"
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
    if ! TMP=$(mktemp "$BIN_DIR/.ecc-diag.XXXXXX"); then
        TMP=""
        bad 'Cannot create a file in %s.' "$BIN_DIR"
        return 1
    fi
    if ! docker cp "$CID:/ecc-diag" "$TMP" >/dev/null 2>&1; then
        bad 'Cannot copy /ecc-diag from %s.' "$IMAGE"
        return 1
    fi
    docker rm "$CID" >/dev/null 2>&1 || true
    CID=""
    chmod 0755 "$TMP"
    # It must run on this processor before it replaces the copy already installed.
    if ! "$TMP" version >/dev/null 2>&1; then
        bad 'The ecc-diag pulled does not run on this server (processor %s).' "$(uname -m)"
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
    warn 'Running the ecc-diag already installed (%s).' "$("$BIN" version 2>/dev/null || echo "$BIN")" >&2
fi

cleanup
trap - EXIT INT TERM
printf '\n' >&2

# With several ECCs on one server: the one of this folder. Docker tells them apart by the compose
# project's name (COMPOSE_PROJECT_NAME in .env, else `name:` in docker-compose.yml), not by their
# folder, and ecc-diag alone would take the one named ecc-sp. So this folder's project goes to
# ecc-diag as --project, unless the command line names one, and only when that project has
# containers: otherwise ecc-diag finds the ECC itself, as before (a compose file that does not
# parse, a stack started under another name, a docker compose too old to print the name). No jq:
# the name is the top-level `name:` line of the YAML `docker compose config` prints (the rest of
# it, the values of .env included, stays in the pipe).
own_project=1
for a in "${args[@]}"; do
    case "$a" in -p | --project | --project=*) own_project=0 ;; esac
done
if [ "$own_project" = 1 ]; then
    PROJECT=$(cd "$ROOT" && timeout 20 docker compose config 2>/dev/null </dev/null | sed -n 's/^name: *//p') || PROJECT=""
    PROJECT=${PROJECT%%$'\n'*}
    PROJECT=${PROJECT//[\"\'$'\r']/}
    FROM=""
    if [ -n "$PROJECT" ]; then
        FROM=$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT" \
            --format '{{.ID}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null) || FROM=""
    fi
    if [ -n "$FROM" ]; then
        args+=(--project "$PROJECT")
        # Two folders with the same name are one ECC for docker: its containers keep the folder
        # that started them (a folder moved since then shows the same way).
        HERE=$(cd "$ROOT" && pwd -P)
        while IFS= read -r row; do
            d=${row#*|}
            [ -n "$d" ] || continue
            if [ "$(readlink -f "$d" 2>/dev/null || printf '%s' "$d")" != "$HERE" ]; then
                warn 'The containers of «%s» were started from another folder: %s' "$PROJECT" "$d" >&2
                info 'For docker, two folders with the same name are one ECC. Another ECC on this server needs its own name: COMPOSE_PROJECT_NAME in its .env (README, «Several ECCs on one server»).' >&2
                break
            fi
        done <<<"$FROM"
    fi
fi

# The diagnosis also goes to a file in /tmp, to open and copy later (for support, a ticket). With a
# terminal, `script` keeps the colours on the screen and the file gets the text without them;
# otherwise `tee`. ECC_DIAG_LOG=0 leaves the file out.
LOG=""
if [ "${ECC_DIAG_LOG:-1}" != 0 ]; then
    LOG="/tmp/ecc-diag-$(hostname -s 2>/dev/null || echo server)-$(date +%Y%m%d-%H%M%S).log"
    (umask 022 && : >"$LOG") 2>/dev/null || LOG=""
fi
if [ -z "$LOG" ]; then
    exec "$BIN" "${args[@]}"
fi
json=0
for a in "${args[@]}"; do [ "$a" = --json ] && json=1; done
rc=0
# Ctrl+C (the end of `watch`) stops ecc-diag, not this script: the file is still finished.
trap ':' INT
set +e
if [ -t 1 ] && [ "$json" = 0 ] && command -v script >/dev/null 2>&1; then
    SHELL=/bin/bash script -q -e -c "$(printf '%q ' "$BIN" "${args[@]}")" "$LOG.raw"
    rc=$?
    # Without the colour codes, the terminal's \r and NUL, and the lines `script` adds itself.
    # (the terminal echoes a NUL as the two characters ^@ at the start of a line). A line drawn
    # again in place (\r, a live line) keeps only its last drawing.
    sed -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e 's/\r$//' -e 's/.*\r//' -e 's/^\^@//' -e '/^Script \(started\|done\) on /d' \
        "$LOG.raw" 2>/dev/null | tr -d '\000' >"$LOG"
    rm -f "$LOG.raw"
elif [ "$json" = 1 ]; then
    "$BIN" "${args[@]}" | tee -i "$LOG"
    rc=${PIPESTATUS[0]}
else
    "$BIN" "${args[@]}" 2>&1 | tee -i "$LOG"
    rc=${PIPESTATUS[0]}
fi
set -e
trap - INT
if [ -s "$LOG" ]; then
    info 'The diagnosis took %s; it is also saved in %s (to open it: %s, with sudo if needed).' "$(ui_elapsed)" "$LOG" "less ${LOG}" >&2
else
    rm -f "$LOG"
fi
exit "$rc"
