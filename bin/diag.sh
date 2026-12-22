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
# (no .env, no jq, a compose file that does not parse).
#
# Optional environment: ECC_DIAG_IMAGE pins an image (for example
# reg.efiscal.cloud/efiscal/md/sp:diag-0.1.0); ECC_DIAG_DIR installs somewhere else than
# /usr/local/bin.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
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
    cat <<EOF
Utilizare: sudo ./bin/diag.sh [check|watch|report] [opțiuni]

Diagnostic pentru acest ECC: de ce core-prepare stă pe «Waiting» sau repornește întruna,
de ce serviciile rămân «Created». Descarcă instrumentul ecc-diag din registry-ul din .env
(${REGISTRY}), îl instalează ca ${BIN} și îl rulează pe acest server.
Instrumentul doar citește: nu pornește, nu oprește și nu modifică nimic din ECC.

  sudo ./bin/diag.sh             verificarea și verdictul (câteva secunde)
  sudo ./bin/diag.sh watch       urmărește pornirea live, până la final (Ctrl+C oprește doar urmărirea)
  sudo ./bin/diag.sh report      verificarea, plus loguri și metrici, într-un fișier pentru suport
  ./bin/diag.sh help             acest text (nu descarcă și nu modifică nimic)

Opțiuni:
  --no-pull      nu descarcă nimic; rulează ecc-diag deja instalat
  celelalte merg la ecc-diag: --offline, --json, -o FIȘIER, -p PROIECT, -v ...

Tot ce afișează diagnosticul se salvează și într-un fișier, de deschis și copiat după nevoie:
  /tmp/ecc-diag-<server>-<data-ora>.log   (calea apare la final; ECC_DIAG_LOG=0 nu îl scrie)

Raportul și fișierul nu conțin parole; trimiteți-le la support@fiscalpartner.md.
Coduri de ieșire: 0 totul în regulă, 1 atenționări, 2 probleme, 3 Docker sau ECC-ul nu a fost
găsit (sau ecc-diag nu a putut fi descărcat), 64 argumente greșite.
EOF
}

say() { printf 'diag.sh: %s\n' "$*" >&2; }

want_help=0
no_pull=0
args=()
for a in "$@"; do
    case "$a" in
        help | -h | --help) want_help=1 ;;
        --no-pull)
            no_pull=1
            continue
            ;;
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
    say "EROARE: comanda docker nu există pe acest server."
    exit 3
fi

CID=""
TMP=""
cleanup() {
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
# fails.
update_tool() {
    local out
    if ! mkdir -p "$BIN_DIR" 2>/dev/null || [ ! -w "$BIN_DIR" ]; then
        say "EROARE: nu pot scrie în ${BIN_DIR}. Rulați cu sudo: sudo ./bin/diag.sh"
        return 1
    fi
    say "descarc ecc-diag: ${IMAGE}"
    if ! out=$(timeout "$PULL_TIMEOUT" docker pull "$IMAGE" 2>&1); then
        say "EROARE: descărcarea nu a reușit (registry-ul nu răspunde sau Docker nu e pornit):"
        printf '%s\n' "$out" | tail -n 5 >&2
        say "Verificați că serverul ajunge la ${REGISTRY} (docker pull ${IMAGE})."
        return 1
    fi
    if ! out=$(docker create "$IMAGE" 2>&1); then
        say "EROARE: nu pot crea containerul din ${IMAGE}: ${out}"
        return 1
    fi
    CID=$out
    if ! TMP=$(mktemp "$BIN_DIR/.ecc-diag.XXXXXX"); then
        TMP=""
        say "EROARE: nu pot crea un fișier în ${BIN_DIR}."
        return 1
    fi
    if ! docker cp "$CID:/ecc-diag" "$TMP" >/dev/null 2>&1; then
        say "EROARE: nu pot copia /ecc-diag din ${IMAGE}."
        return 1
    fi
    docker rm "$CID" >/dev/null 2>&1 || true
    CID=""
    chmod 0755 "$TMP"
    # It must run on this processor before it replaces the copy already installed.
    if ! "$TMP" version >/dev/null 2>&1; then
        say "EROARE: ecc-diag descărcat nu rulează pe acest server (procesor $(uname -m))."
        return 1
    fi
    if ! mv -f "$TMP" "$BIN"; then
        say "EROARE: nu pot înlocui ${BIN}."
        return 1
    fi
    TMP=""
    say "instalat: ${BIN} ($("$BIN" version 2>/dev/null))"
}

if [ "$no_pull" = 1 ]; then
    if [ ! -x "$BIN" ]; then
        say "EROARE: ${BIN} nu este instalat încă; rulați fără --no-pull."
        exit 3
    fi
elif ! update_tool; then
    cleanup
    if [ ! -x "$BIN" ]; then
        exit 3
    fi
    say "ATENȚIE: rulez ecc-diag deja instalat ($("$BIN" version 2>/dev/null || echo "$BIN"))."
fi

cleanup
trap - EXIT INT TERM
printf '\n' >&2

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
    # (the terminal echoes a NUL as the two characters ^@ at the start of a line)
    sed -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e 's/\r$//' -e 's/^\^@//' -e '/^Script \(started\|done\) on /d' \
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
    say "diagnosticul este salvat și în ${LOG} (de deschis: less ${LOG}; cu sudo dacă e nevoie)"
else
    rm -f "$LOG"
fi
exit "$rc"
