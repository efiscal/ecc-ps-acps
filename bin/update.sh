#!/bin/bash
#
# Checks and applies the updates of this ECC: its images in the registry and this package on
# GitHub. Its messages come from _ui.sh: the chosen language (--lang, ECC_LANG, .ecc-lang; English
# by default), the local time at the start of each line, a live line while a long wait runs, and
# how long each step took.
#
#     sudo ./bin/update.sh                    checks only (the default): what runs, what is available
#     sudo ./bin/update.sh apply              updates: backup, maintenance, checks, rollback on error
#     sudo ./bin/update.sh rollback [TS]      back to the state before an update (the last by default)
#     sudo ./bin/update.sh maintenance on|off|status
#     sudo ./bin/update.sh backup|restore     the same as bin/backup.sh and bin/restore.sh
#     ./bin/update.sh history [N] | help
#
# apply, in order:
#   1. saves the state before, in .ecc-update/updates/<TS>/: the configuration files, the image
#      and the version each service runs, the package's commit;
#   2. when the package is behind GitHub, runs bin/git-update.sh, then runs itself again, as the
#      new version of this script (ECC_UPDATE_TS carries the state folder over, ECC_UPDATE_T0 and
#      ECC_UPDATE_STEPS the time and the steps so far);
#   3. tags the images that run as ecc-rollback/<project>:<service>-<TS>, so they stay on disk;
#   4. pulls the new images while the ECC still runs, and stops there when no service would change
#      (neither its image nor its configuration: compose's config hash);
#   5. backup (bin/backup.sh --leave-stopped): maintenance, the background services finish, the
#      stack stops, the volumes are archived and checked; the stack stays stopped;
#   6. starts the new version in maintenance: Redis and the database, core-prepare (the
#      migrations), maintenance again, the services; checks them; asks; ends maintenance and
#      checks the API, the proxy and that nothing restarts;
#   7. on an error: keeps the ECC in maintenance, says what failed and offers the rollback (the
#      old images, the old configuration files, the volumes from the backup). Before maintenance
#      ended the ECC took no request since the backup, so the rollback loses nothing and the
#      default answer is yes; after it, the default is no and the person decides.
#
# It does not use _common.sh and never exports .env into its environment: an exported variable
# would win over .env for docker compose, and a rollback puts the old .env back while it runs.
#
# history.log stays in English whatever the language, for support; maint_ended_since reads its
# «maintenance off» and «restore …: OK» lines.
#
# Exit codes: 0 up to date or done; 10 an update exists (check); 1 failed; 2 could not check
# (registry, GitHub); 3 no Docker, no ECC or no .env here; 64 wrong arguments.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
SELF="$ROOT/bin/update.sh"
cd "$ROOT"
# shellcheck source=_ecc.sh
source "$ROOT/bin/_ecc.sh"

UPDATES_DIR="$ECC_STATE_DIR/updates"
KEEP_ROLLBACKS=${ECC_KEEP_ROLLBACKS:-3}
KEEP_UPDATE_DIRS=${ECC_KEEP_UPDATE_DIRS:-10}
REG_TIMEOUT=${ECC_REGISTRY_TIMEOUT:-15}
MIN_DOCKER_FREE_KB=$((2 * 1024 * 1024))
ACCEPT_MANIFEST="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json"

usage() {
    ui_help update <<'EOF'
Usage: sudo ./bin/update.sh [command] [options]

Checks and applies the updates of this ECC: its images in the registry and the package
on GitHub. Without a command it only checks: it pulls no image, stops nothing and
changes nothing.

Commands:
  check                 checks the version that runs and the newest one available (default)
  apply                 updates: backup, maintenance, migration, checks; on an error it
                        offers to go back to the version from before
  rollback [DATE-TIME]  goes back to the state before an update (the last one by default)
  maintenance on|off|status
                        ECC's maintenance: requests get 503, the background services stop
  backup [options]      a backup, the same as ./bin/backup.sh
  restore [options]     a restore, the same as ./bin/restore.sh
  history [N]           the last N operations (default 20)
  help                  this help

The ECC version (the tag of CORE_VERSION in .env, for example efiscal/md/sp:v1.1):
  by default apply updates only within the current line (v1.1 → the newest v1.1.x).
  When the registry has a newer line (v1.2), apply asks whether to move to it (default
  NO; --yes does not change the line). Moving migrates the database: going back is
  possible only from a backup.

Options:
  -y, --yes             no questions: the default answer is taken at each one
  --to vX.Y             apply moves ECC to the line vX.Y (or to the fixed version vX.Y.Z)
                        without asking about the line, for example:
                        sudo ./bin/update.sh apply --to v1.2
  --no-backup           apply without a backup (not recommended: on an error the data
                        cannot be restored)
  -d, --dir FOLDER      where the backups are (default ./backups or the variable BACKUP_DIR)
  --keep-maintenance    apply leaves ECC in maintenance at the end (to end it:
                        maintenance off)
  --skip-git            does not check or update the package from GitHub
  --no-color            no colours
  --lang xx             language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh)

Each line starts with the local time; a long wait shows a live line with the seconds
passed; apply and rollback end with the duration of each step and the total.

Exit codes: 0 up to date or done; 10 an update exists (check); 1 failed;
2 could not check (registry, GitHub); 3 no Docker, no ECC or no .env here;
64 wrong arguments.
EOF
}

# ---------------------------------------------------------------------------------------------
# Arguments

# --lang was read by _ui.sh and exported as ECC_LANG (backup.sh and git-update.sh speak the same
# language): it is left out of the arguments here.
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --lang)
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --lang=*) shift ;;
        *)
            ARGS+=("$1")
            shift
            ;;
    esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

CMD=check
CMD_ARGS=()
POS=()
NO_BACKUP=0
KEEP_MAINT=0
SKIP_GIT=0
TO_TAG=""
BACKUP_DIR="${BACKUP_DIR:-backups}"

if [ $# -gt 0 ]; then
    case "$1" in
        check | apply | rollback | maintenance | history | help | backup | restore)
            CMD=$1
            shift
            ;;
        -h | --help)
            CMD=help
            shift
            ;;
        -*) ;;
        *)
            bad 'Unknown command: %s' "$1" >&2
            usage >&2
            exit 64
            ;;
    esac
fi
case "$CMD" in
    backup) exec "$ROOT/bin/backup.sh" "$@" ;;
    restore) exec "$ROOT/bin/restore.sh" "$@" ;;
esac
CMD_ARGS=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        -y | --yes) export ECC_ASSUME_YES=1 ;;
        --no-backup) NO_BACKUP=1 ;;
        -d | --dir)
            [ -n "${2:-}" ] || die_code 64 '%s needs a folder.' "$1"
            BACKUP_DIR=$2
            shift
            ;;
        --keep-maintenance) KEEP_MAINT=1 ;;
        --skip-git) SKIP_GIT=1 ;;
        --to | --to=*)
            if [ "$1" = --to ]; then
                [ -n "${2:-}" ] || die_code 64 '--to needs a version, for example --to v1.2'
                TO_TAG=$2
                shift
            else
                TO_TAG=${1#--to=}
            fi
            TO_TAG="v${TO_TAG#v}"
            [[ "$TO_TAG" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ||
                die_code 64 '--to %s: a version is written vX.Y (a line) or vX.Y.Z (a fixed version).' "$TO_TAG"
            ;;
        --no-color)
            export NO_COLOR=1
            ui_init
            ;;
        -h | --help) CMD=help ;;
        -*) die_code 64 'Unknown option: %s (see ./bin/update.sh help)' "$1" ;;
        *) POS+=("$1") ;;
    esac
    shift
done

# ---------------------------------------------------------------------------------------------
# Small helpers

# A duration in English, for history.log (the screen uses _ui_dur, in the chosen language).
en_dur() {
    local s=$1
    if [ "$s" -ge 60 ]; then printf '%d min %02d s' $((s / 60)) $((s % 60)); else printf '%d s' "$s"; fi
}

# 20261221-163000 → 2026-12-21 16:30:00
ts_human() {
    local t=$1
    printf '%s-%s-%s %s:%s:%s' "${t:0:4}" "${t:4:2}" "${t:6:2}" "${t:9:2}" "${t:11:2}" "${t:13:2}"
}

human_kb() {
    awk -v k="${1:-0}" 'BEGIN{ split("KB MB GB TB", u, " "); i = 1;
        while (k >= 1024 && i < 4) { k /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), k, u[i] }'
}

git_head() { git -C "$ROOT" -c safe.directory="$ROOT" rev-parse --short HEAD 2>/dev/null || true; }

svc_image() { ecc_cfg | jq -r --arg s "$1" '.services[$s].image // empty'; }

TMPD=""
tmp_init() {
    [ -n "$TMPD" ] && return 0
    TMPD=$(mktemp -d "${TMPDIR:-/tmp}/ecc-update.XXXXXX")
    REG_BODY="$TMPD/body"
    REG_HDR="$TMPD/hdr"
    REG_AUTH="$TMPD/auth"
}
tmp_clean() {
    [ -z "$TMPD" ] || rm -rf "$TMPD"
    TMPD=""
}

# The last line of `git-update.sh --short`, without the time a die line starts with.
pkg_short() {
    local out rc=0
    out=$("$ROOT/bin/git-update.sh" --short 2>&1) || rc=$?
    out=$(printf '%s\n' "$out" | tail -n 1)
    PKG_LINE=${out#\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] }
    return "$rc"
}

# Docker, compose, jq, .env and docker-compose.yml, with these messages and exit codes. .env is
# read in a subshell, for REGISTRY_DOMAIN only (see the header).
load_stack() {
    command -v docker >/dev/null 2>&1 || die_code 3 'Docker is not installed on this server.'
    docker info >/dev/null 2>&1 || die_code 3 'Docker does not answer. Run it with sudo: %s' "sudo ./bin/update.sh ${CMD}"
    docker compose version >/dev/null 2>&1 || die_code 3 'docker compose is missing (the Compose v2 plugin).'
    command -v jq >/dev/null 2>&1 || die_code 3 'jq is missing: dnf install jq   or   apt install jq'
    command -v curl >/dev/null 2>&1 || die_code 3 'curl is missing: dnf install curl   or   apt install curl'
    [ -f .env ] || die_code 3 'The .env file is missing from %s.' "$ROOT"
    REGISTRY_DOMAIN=$(set +u; set -a; . ./.env >/dev/null 2>&1; printf '%s' "${REGISTRY_DOMAIN:-}") || REGISTRY_DOMAIN=""
    REGISTRY_DOMAIN=${REGISTRY_DOMAIN//$'\r'/}
    PROJECT=$(docker compose config --format json 2>/dev/null | jq -r '.name // empty') || PROJECT=""
    [ -n "$PROJECT" ] || die_code 3 'docker-compose.yml cannot be read. Check it with: %s' 'docker compose config'
    ecc_roles || die_code 3 'Cannot find the ECC services in docker-compose.yml.'
    [ -n "$CORE_IMAGE" ] || die_code 3 'Cannot find the ECC image (the service %s) in docker-compose.yml.' "$PREPARE_SVC"
    ARCH=$(docker version --format '{{.Server.Arch}}' 2>/dev/null) || ARCH=""
    ARCH=${ARCH:-amd64}
}

# ---------------------------------------------------------------------------------------------
# The registry (Docker Registry API v2, as Harbor at reg.efiscal.cloud): anonymous reads, with
# the Bearer token the registry asks for. http only for a registry on this machine.

declare -A REG_TOKENS=()
REG_CODE=""

reg_scheme() {
    case "$1" in
        localhost | localhost:* | 127.* | "[::1]" | "[::1]:"*) echo http ;;
        *) echo https ;;
    esac
}

# REF → REG_HOST, REG_REPO, REG_TAG
parse_ref() {
    local ref=$1 first rest
    first=${ref%%/*}
    if [[ "$ref" == */* ]] && { [[ "$first" == *.* ]] || [[ "$first" == *:* ]] || [ "$first" = localhost ]; }; then
        REG_HOST=$first
        rest=${ref#*/}
    else
        REG_HOST=registry-1.docker.io
        rest=$ref
        [[ "$rest" == */* ]] || rest="library/$rest"
    fi
    if [[ "${rest##*/}" == *:* ]]; then
        REG_REPO=${rest%:*}
        REG_TAG=${rest##*:}
    else
        REG_REPO=$rest
        REG_TAG=latest
    fi
}

# One request; prints the HTTP status (000 when nothing answers). The token goes in a header
# file, not on the command line, where other users of the server could see it.
_reg_curl() {
    local method=$1 url=$2 accept=$3 key=$4
    local -a a=(-sS -L --max-time "$REG_TIMEOUT" -o "$REG_BODY" -D "$REG_HDR" -w '%{http_code}')
    [ "$method" = HEAD ] && a+=(-I)
    [ -z "$accept" ] || a+=(-H "Accept: ${accept}")
    if [ -n "${REG_TOKENS[$key]:-}" ]; then
        printf 'Authorization: Bearer %s\n' "${REG_TOKENS[$key]}" >"$REG_AUTH"
        a+=(-H "@${REG_AUTH}")
    fi
    curl "${a[@]}" "$url" 2>/dev/null || true
}

hdr_value() { tr -d '\r' <"$REG_HDR" | { grep -i "^$1:" || true; } | tail -n 1 | sed 's/^[^:]*: *//'; }

# reg_get METHOD PATH ACCEPT: a request to REG_HOST about REG_REPO (parse_ref first). Sets
# REG_CODE; returns 0 on 200.
reg_get() {
    local method=$1 path=$2 accept=$3 key="${REG_HOST}/${REG_REPO}" url chal realm service scope tok
    local -a q=()
    url="$(reg_scheme "$REG_HOST")://${REG_HOST}${path}"
    REG_CODE=$(_reg_curl "$method" "$url" "$accept" "$key")
    if [ "$REG_CODE" = 401 ] && [ -z "${REG_TOKENS[$key]:-}" ]; then
        chal=$(tr -d '\r' <"$REG_HDR" | { grep -i '^www-authenticate: *bearer' || true; } | tail -n 1)
        realm=$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<<"$chal")
        service=$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<<"$chal")
        scope=$(sed -n 's/.*scope="\([^"]*\)".*/\1/p' <<<"$chal")
        [ -n "$realm" ] || return 1
        [ -z "$service" ] || q+=(--data-urlencode "service=${service}")
        [ -z "$scope" ] || q+=(--data-urlencode "scope=${scope}")
        tok=$(curl -sS -G --max-time "$REG_TIMEOUT" "${q[@]}" "$realm" 2>/dev/null |
            jq -r '.token // .access_token // empty' 2>/dev/null) || tok=""
        [ -n "$tok" ] || return 1
        REG_TOKENS[$key]=$tok
        REG_CODE=$(_reg_curl "$method" "$url" "$accept" "$key")
    fi
    [ "$REG_CODE" = 200 ]
}

reg_why() {
    case "${REG_CODE:-000}" in
        000) t 'no answer in %s s' "$REG_TIMEOUT" ;;
        401 | 403) t 'access refused, HTTP %s' "$REG_CODE" ;;
        404) t 'the image is not there, HTTP 404' ;;
        *) printf 'HTTP %s' "$REG_CODE" ;;
    esac
}

# remote_info REF [1]: R_DIGEST, the digest of the tag's manifest (the one `docker pull` records
# in RepoDigests); with 1 also R_VERSION, the label BUILD_VERSION of the image for this server's
# architecture (three more requests: the platform's manifest, then its configuration).
remote_info() {
    local ref=$1 want=${2:-0} pd="" cfg=""
    R_DIGEST=""
    R_VERSION=""
    parse_ref "$ref"
    reg_get GET "/v2/${REG_REPO}/manifests/${REG_TAG}" "$ACCEPT_MANIFEST" || return 1
    R_DIGEST=$(hdr_value docker-content-digest)
    [ -n "$R_DIGEST" ] || R_DIGEST="sha256:$(sha256sum "$REG_BODY" | cut -d' ' -f1)"
    [ "$want" = 1 ] || return 0
    if jq -e '.manifests | type == "array"' "$REG_BODY" >/dev/null 2>&1; then
        pd=$(jq -r --arg a "$ARCH" '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a)][0].digest // empty' "$REG_BODY" 2>/dev/null) || pd=""
        [ -n "$pd" ] || return 0
        reg_get GET "/v2/${REG_REPO}/manifests/${pd}" "$ACCEPT_MANIFEST" || return 0
    fi
    cfg=$(jq -r '.config.digest // empty' "$REG_BODY" 2>/dev/null) || cfg=""
    [ -n "$cfg" ] || return 0
    reg_get GET "/v2/${REG_REPO}/blobs/${cfg}" "" || return 0
    R_VERSION=$(jq -r '.config.Labels.BUILD_VERSION // empty' "$REG_BODY" 2>/dev/null) || R_VERSION=""
    return 0
}

# The tags of REG_REPO (parse_ref first), one per line, page after page (Link: rel="next").
# Run with a redirection, not in $(...), so the token stays for the next requests.
reg_tags() {
    local path="/v2/${REG_REPO}/tags/list" next pages=0
    while [ -n "$path" ] && [ "$pages" -lt 20 ]; do
        reg_get GET "$path" "application/json" || return 1
        jq -r '.tags[]? // empty' "$REG_BODY" 2>/dev/null || true
        next=$(hdr_value link | sed -n 's/^<\([^>]*\)>.*rel="\{0,1\}next.*/\1/p')
        case "$next" in
            http://* | https://*) next="/${next#*://*/}" ;;
        esac
        path=$next
        pages=$((pages + 1))
    done
}

# The digests the local image REF was pulled with, one per line.
local_digests() {
    local ref=$1 repo=$1
    [[ "${ref##*/}" == *:* ]] && repo=${ref%:*}
    docker image inspect "$ref" --format '{{json .RepoDigests}}' 2>/dev/null |
        jq -r --arg r "$repo" '.[]? | select(startswith($r + "@")) | sub(".*@"; "")' 2>/dev/null || true
}

# ---------------------------------------------------------------------------------------------
# check

UPD_ITEMS=()

check_images() {
    local ref s id want short label lid lver ldig run_ver rdig rver
    local -a refs=() ordered=() svcs=() stale=()
    IMG_UPDATE=0
    IMG_UNKNOWN=0
    mapfile -t refs < <(ecc_cfg | jq -r '[.services[] | .image // empty] | unique | .[]')
    ordered=("$CORE_IMAGE")
    for ref in "${refs[@]}"; do [ "$ref" = "$CORE_IMAGE" ] || ordered+=("$ref"); done
    for ref in "${ordered[@]}"; do
        mapfile -t svcs < <(ecc_cfg | jq -r --arg i "$ref" '.services | to_entries[] | select(.value.image == $i) | .key')
        short=${ref#*/}
        if [ "$ref" = "$CORE_IMAGE" ]; then
            label="ECC (${short})"
            want=1
        else
            label="${svcs[*]} (${short})"
            want=0
        fi
        lid=$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null || true)
        lver=$(img_version "$ref" || true)
        ldig=$(local_digests "$ref")
        stale=()
        run_ver=""
        for s in "${svcs[@]}"; do
            id=$(ctr_field "$s" '{{.Image}}' || true)
            [ -n "$id" ] || continue
            [ -n "$run_ver" ] || run_ver=$(ctr_version "$s" || true)
            if [ -n "$lid" ] && [ "$id" != "$lid" ]; then stale+=("$s"); fi
        done
        [ "$want" = 1 ] && run_ver=$(running_version)
        rdig=""
        rver=""
        spin_start 'Asking the registry about %s...' "$short"
        if remote_info "$ref" "$want"; then
            rdig=$R_DIGEST
            rver=$R_VERSION
        fi
        spin_stop -
        if [ -z "$rdig" ]; then
            warn '%s: cannot read the registry (%s).' "$label" "$(reg_why)"
            IMG_UNKNOWN=1
        elif [ -z "$lid" ]; then
            if [ -n "$rver" ]; then
                warn '%s: the image is not pulled on this server; the registry has %s.' "$label" "$rver"
            else
                warn '%s: the image is not pulled on this server.' "$label"
            fi
            IMG_UPDATE=1
            UPD_ITEMS+=("$(t '%s: an image to pull' "$label")")
        elif ! grep -qxF -- "$rdig" <<<"$ldig"; then
            if [ "$want" = 1 ]; then
                if [ -n "$rver" ] && [ "$rver" = "$run_ver" ]; then
                    warn '%s: runs %s; the registry has a rebuilt image of the same version.' "$label" "$run_ver"
                else
                    warn '%s: runs %s; the registry has %s.' "$label" "${run_ver:-?}" "${rver:-$(t 'a new version')}"
                fi
                UPD_ITEMS+=("ECC ${run_ver:-?} → ${rver:-$(t 'a new version')}")
            else
                warn '%s: the registry has a new image.' "$label"
                UPD_ITEMS+=("$(t '%s: a new image' "$label")")
            fi
            IMG_UPDATE=1
        elif [ "${#stale[@]}" -gt 0 ]; then
            warn '%s: the new version%s is pulled, but the old one still runs in: %s.' "$label" "${lver:+ ($lver)}" "${stale[*]}"
            IMG_UPDATE=1
            UPD_ITEMS+=("$(t '%s: to apply the image already pulled%s' "$label" "${lver:+ ($lver)}")")
        else
            ok '%s: up to date%s.' "$label" "${run_ver:+, $run_ver}"
        fi
    done
    check_lines
}

# a < b as versions (1.1.296 < 1.2.71)
version_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }

# The ECC's line, from the tag of its image (CORE_VERSION in .env: v1.1 follows the line, v1.1.296
# is a fixed version) and the tags in the registry:
#   CUR_TAG v1.1, CUR_LINE 1.1, CUR_PIN 1.1.296 or empty, LINE_LATEST the newest 1.1.x,
#   NEXT_LINE the closest newer line with its own tag (1.2) and NEXT_LATEST its newest release,
#   NEWER_LINES every newer line (v1.2 v1.3), CORE_REPO efiscal/md/sp.
# Returns 1 when the tag is not a version or the registry's list cannot be read ($TMPD/tags).
line_info() {
    CUR_TAG="" CUR_LINE="" CUR_PIN="" LINE_LATEST="" NEXT_LINE="" NEXT_LATEST="" NEWER_LINES=""
    parse_ref "$CORE_IMAGE"
    CORE_REPO=$REG_REPO
    CUR_TAG=$REG_TAG
    [[ "$CUR_TAG" =~ ^v([0-9]+)\.([0-9]+)(\.([0-9]+))?$ ]] || return 1
    CUR_LINE="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    CUR_PIN="${BASH_REMATCH[4]:+${CUR_LINE}.${BASH_REMATCH[4]}}"
    reg_tags >"$TMPD/tags" 2>/dev/null || return 1
    LINE_LATEST=$(sed -n "s/^v\(${CUR_LINE//./\\.}\.[0-9][0-9]*\)$/\1/p" "$TMPD/tags" | sort -V | tail -n 1)
    NEWER_LINES=$(sed -n 's/^v\([0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' "$TMPD/tags" | sort -V | awk -v c="$CUR_LINE" '
        function key(v,  a) { split(v, a, "."); return a[1] * 100000 + a[2] }
        key($0) > key(c) { printf "%s ", $0 }')
    NEWER_LINES=${NEWER_LINES% }
    NEXT_LINE=${NEWER_LINES%% *}
    if [ -n "$NEXT_LINE" ]; then
        NEXT_LATEST=$(sed -n "s/^v\(${NEXT_LINE//./\\.}\.[0-9][0-9]*\)$/\1/p" "$TMPD/tags" | sort -V | tail -n 1)
    fi
    return 0
}

# line_info with a live line (the list of tags can take a few requests).
line_info_live() {
    local rc=0
    spin_start 'Reading the list of versions in the registry...'
    line_info || rc=$?
    spin_stop -
    return "$rc"
}

# « (the newest version 1.2.71)» after the new line's name, or nothing.
next_latest_txt() {
    [ -z "$NEXT_LATEST" ] || printf ' (%s)' "$(t 'the newest version %s' "$NEXT_LATEST")"
}

# check: the line, a fixed version behind its line, a newer line (an update that needs a yes).
check_lines() {
    if ! line_info_live; then
        [ -z "$CUR_LINE" ] || info 'The list of versions in the registry cannot be read (%s).' "$(reg_why)"
        return 0
    fi
    if [ -n "$LINE_LATEST" ]; then
        info 'Line %s: the newest published version is %s.' "$CUR_LINE" "$LINE_LATEST"
        if [ -n "$CUR_PIN" ] && version_lt "$CUR_PIN" "$LINE_LATEST"; then
            warn 'CORE_VERSION in .env is fixed at v%s; apply offers %s.' "$CUR_PIN" "$LINE_LATEST"
            IMG_UPDATE=1
            UPD_ITEMS+=("$(t 'ECC %s → %s (the version fixed in .env)' "$CUR_PIN" "$LINE_LATEST")")
        fi
    fi
    if [ -n "$NEXT_LINE" ]; then
        warn 'There is a new line %s%s. Moving to it happens only with your confirmation.' "$NEXT_LINE" "$(next_latest_txt)"
        IMG_UPDATE=1
        UPD_ITEMS+=("$(t 'the new line %s%s: apply asks (default NO), or directly: %s' "$NEXT_LINE" "${NEXT_LATEST:+ ($NEXT_LATEST)}" "sudo ./bin/update.sh apply --to v${NEXT_LINE}")")
        [ "$NEWER_LINES" = "$NEXT_LINE" ] || info 'New lines in the registry: %s.' "$NEWER_LINES"
    fi
}

check_stack() {
    local s st n=0 nrun=0 code m last size ver age when bdir mnt_b free_b d mnt_d="" free_d=""
    local -a probs=()
    for s in "${ALL_SVCS[@]}"; do
        st=$(ctr_state "$s")
        if [ "$s" = "$PREPARE_SVC" ]; then
            case "$st" in
                exited) [ "$(ctr_exitcode "$s")" = 0 ] || probs+=("$(t '%s: failed (code %s)' "$s" "$(ctr_exitcode "$s")")") ;;
                running) probs+=("$(t '%s: runs, the database migration is in progress' "$s")") ;;
                absent) ;;
                *) probs+=("${s}: ${st}") ;;
            esac
            continue
        fi
        n=$((n + 1))
        if [ "$st" = running ]; then
            nrun=$((nrun + 1))
            if [ "$s" != "$HTTP_SVC" ] && [ "$(ctr_health "$s")" = unhealthy ]; then
                probs+=("$(t '%s: runs, but is not healthy' "$s")")
            fi
        else
            probs+=("${s}: ${st}")
        fi
    done
    if [ "$nrun" = "$n" ]; then
        ok 'All services run (%d of %d).' "$nrun" "$n"
    elif [ "$nrun" = 0 ]; then
        warn 'ECC does not run: no service is started.'
        probs=()
    else
        warn '%d of %d services run.' "$nrun" "$n"
    fi
    for s in ${probs[@]+"${probs[@]}"}; do warn '%s' "$s"; done

    m=$(maint_state)
    [ "$m" != on ] || warn 'ECC is in maintenance: requests get 503. To end it: %s' 'sudo ./bin/update.sh maintenance off'
    if ctr_running "$HTTP_SVC"; then
        code=$(http_health)
        case "$code" in
            200) ok 'The API answers (200).' ;;
            *) bad 'The API does not answer (/api/health: %s).' "$code" ;;
        esac
    fi

    last=$(ls -1 "$BACKUP_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort | tail -n 1) || last=""
    if [ -n "$last" ]; then
        size=$(du -sh "$BACKUP_DIR/$last" 2>/dev/null | cut -f1)
        ver=$(sed -n 's/^ECC_VERSION=//p' "$BACKUP_DIR/$last/config/ecc-info.env" 2>/dev/null | tail -n 1)
        age=$((($(date +%s) - $(date -d "$(ts_human "$last")" +%s 2>/dev/null || date +%s)) / 86400))
        case "$age" in
            0) when=$(t 'today') ;;
            1) when=$(t 'yesterday') ;;
            *) when=$(t '%d days ago' "$age") ;;
        esac
        info 'The last backup: %s (%s)%s, %s, in %s/' "$(ts_human "$last")" "$when" "${ver:+, ECC $ver}" "${size:-?}" "$BACKUP_DIR/$last"
        [ "$age" -le 7 ] || warn 'The last backup is %d days old. Make one: %s' "$age" 'sudo ./bin/update.sh backup'
    else
        warn 'No backup in %s/. Make one: %s' "$BACKUP_DIR" 'sudo ./bin/update.sh backup'
    fi

    bdir=$BACKUP_DIR
    [ -d "$bdir" ] || bdir=$ROOT
    read -r mnt_b free_b < <(df -Pk "$bdir" 2>/dev/null | awk 'NR==2{print $6, $4}') || true
    d=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)
    if [ -n "$d" ]; then
        read -r mnt_d free_d < <(df -Pk "$d" 2>/dev/null | awk 'NR==2{print $6, $4}') || true
    fi
    if [ -n "${free_b:-}" ]; then
        if [ -n "$mnt_d" ] && [ "$mnt_d" != "$mnt_b" ]; then
            info 'Free space: %s on %s (backups), %s on %s (Docker).' "$(human_kb "$free_b")" "$mnt_b" "$(human_kb "$free_d")" "$mnt_d"
        else
            info 'Free space: %s on %s (backups and Docker).' "$(human_kb "$free_b")" "$mnt_b"
        fi
        [ "${free_d:-$free_b}" -ge "$MIN_DOCKER_FREE_KB" ] ||
            warn 'Less than 2 GB free for new images on %s.' "${mnt_d:-$mnt_b}"
    fi
}

cmd_check() {
    local pkg_rc=0 upd=0 unk=0 rc=0 it
    load_stack
    tmp_init
    ctr_cache_on
    # A quick check: no «Step took» line after each step, one total at the end.
    UI_STEP_TIMES=0
    ui_title 'ECC: checking for updates'
    info 'Folder: %s   Docker project: %s' "$ROOT" "$PROJECT"

    step 'The package (scripts and configuration, from GitHub)'
    if [ "$SKIP_GIT" = 1 ]; then
        info 'Not checked (--skip-git).'
    else
        spin_start 'Asking GitHub about the package...'
        pkg_short || pkg_rc=$?
        spin_stop -
        case "$pkg_rc" in
            0) ok '%s' "$PKG_LINE" ;;
            10)
                warn '%s' "$PKG_LINE"
                upd=1
                UPD_ITEMS+=("$(t 'the package: %s' "$PKG_LINE")")
                ;;
            3) info '%s' "$PKG_LINE" ;;
            *)
                bad '%s' "$PKG_LINE"
                unk=1
                ;;
        esac
    fi

    step 'The images (registry: %s)' "${REGISTRY_DOMAIN:-?}"
    check_images
    [ "$IMG_UPDATE" = 0 ] || upd=1
    [ "$IMG_UNKNOWN" = 0 ] || unk=1

    step 'The state of ECC'
    check_stack

    step 'Result'
    if [ "$upd" = 1 ]; then
        warn 'There is an update:'
        for it in "${UPD_ITEMS[@]}"; do item '- %s' "$it"; done
        info 'Apply it (backup, maintenance, checks, rollback on an error):'
        item '%s' 'sudo ./bin/update.sh apply'
        rc=10
    elif [ "$unk" = 1 ]; then
        warn 'Not everything could be checked (see above); what could be checked is up to date.'
        rc=2
    else
        ok 'ECC is up to date.'
    fi
    info 'Checked in %s.' "$(ui_elapsed)"
    return "$rc"
}

# ---------------------------------------------------------------------------------------------
# The state of one update: .ecc-update/updates/<TS>/
#   info.env     KEY=VALUE: STATUS (started, aborted, applying, failed, ok, rolled-back,
#                rollback-failed), versions, backup, git, maintenance
#   images.tsv   service, image reference, image id that ran, its version, rollback tag
#   config/      docker-compose.yml, .env and docker/ as they were

UPD_DIR=""
TS=""
OLD_VERSION=""
NEW_VERSION=""
BACKUP_TS=""
PHASE=""
HANDLING=0

upd_set() {
    local k=$1 v=$2 f="$UPD_DIR/info.env"
    [ -n "$UPD_DIR" ] && [ -d "$UPD_DIR" ] || return 0
    { grep -v "^${k}=" "$f" 2>/dev/null || true; printf '%s=%s\n' "$k" "$v"; } >"$f.tmp" && mv -f "$f.tmp" "$f"
}
upd_get() { sed -n "s/^$2=//p" "$1/info.env" 2>/dev/null | tail -n 1; }

snapshot_state() {
    local s ref id ver tag
    ecc_state_dir
    mkdir -p "$UPDATES_DIR" "$UPD_DIR/config"
    ecc_own "$UPDATES_DIR" "$UPD_DIR" "$UPD_DIR/config"
    cp -a docker-compose.yml "$UPD_DIR/config/"
    [ ! -f .env ] || cp -a .env "$UPD_DIR/config/"
    [ ! -d docker ] || cp -a docker "$UPD_DIR/config/"
    OLD_VERSION=$(running_version)
    upd_set TS "$TS"
    upd_set STATUS started
    upd_set STARTED "$(date '+%Y-%m-%d %H:%M:%S %z')"
    upd_set USER "${SUDO_USER:-$(id -un)}"
    upd_set PROJECT "$PROJECT"
    upd_set OLD_VERSION "$OLD_VERSION"
    upd_set GIT_OLD "$(git_head)"
    upd_set WAS_MAINT "$(maint_state)"
    : >"$UPD_DIR/images.tsv"
    for s in "${ALL_SVCS[@]}"; do
        ref=$(svc_image "$s")
        id=$(ctr_field "$s" '{{.Image}}' || true)
        ver=$(ctr_version "$s" || true)
        tag=""
        if [ -n "$id" ]; then
            tag="ecc-rollback/${PROJECT}:${s}-${TS}"
            docker tag "$id" "$tag" >/dev/null 2>&1 || tag=""
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$s" "$ref" "$id" "$ver" "$tag" >>"$UPD_DIR/images.tsv"
    done
}

# The image references point again to the images that run (after an update that stopped before
# changing the ECC: the pulled images must not start by themselves at the next ./bin/start.sh).
repoint_running() {
    local dir=$1 s ref id ver tag
    while IFS=$'\t' read -r s ref id ver tag; do
        [ -n "$ref" ] && [ -n "$id" ] || continue
        docker tag "$id" "$ref" >/dev/null 2>&1 || true
    done <"$dir/images.tsv"
}

drop_rollback_tags() {
    local ts=$1 t
    while read -r t; do
        [ -n "$t" ] && docker rmi "$t" >/dev/null 2>&1 || true
    done < <(docker images --format '{{.Repository}}:{{.Tag}}' "ecc-rollback/${PROJECT}" 2>/dev/null | grep -- "-${ts}\$" || true)
}

# Keeps the images of the last KEEP_ROLLBACKS updates and the last KEEP_UPDATE_DIRS state folders.
# Removing a tag deletes the image only when nothing else uses it.
prune_rollbacks() {
    local t d n=0
    local -a tss=() dirs=()
    mapfile -t tss < <(docker images --format '{{.Tag}}' "ecc-rollback/${PROJECT}" 2>/dev/null | grep -oE '[0-9]{8}-[0-9]{6}$' | sort -ru || true)
    for t in ${tss[@]+"${tss[@]}"}; do
        n=$((n + 1))
        [ "$n" -le "$KEEP_ROLLBACKS" ] || drop_rollback_tags "$t"
    done
    n=0
    mapfile -t dirs < <(ls -1 "$UPDATES_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r || true)
    for d in ${dirs[@]+"${dirs[@]}"}; do
        n=$((n + 1))
        [ "$n" -le "$KEEP_UPDATE_DIRS" ] || rm -rf "${UPDATES_DIR:?}/${d}"
    done
}

# Each service whose container would change: a new image, a new configuration (compose's config
# hash), or no container yet. CHANGED and REASON (in the chosen language).
declare -A REASON=()
CHANGED=()
detect_changes() {
    local s ref newid curid hc nv ov
    local -A hashes=()
    CHANGED=()
    while read -r s hc; do
        [ -n "$s" ] && hashes[$s]=$hc
    done < <(docker compose config --hash '*' 2>/dev/null || true)
    for s in "${ALL_SVCS[@]}"; do
        ref=$(svc_image "$s")
        newid=$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null || true)
        curid=$(ctr_field "$s" '{{.Image}}' || true)
        if [ -z "$curid" ]; then
            CHANGED+=("$s")
            REASON[$s]=$(t 'the container does not exist yet')
        elif [ -n "$newid" ] && [ "$newid" != "$curid" ]; then
            nv=$(img_version "$ref" || true)
            ov=$(ctr_version "$s" || true)
            CHANGED+=("$s")
            REASON[$s]=$(t 'a new image')
            if [ -n "$nv$ov" ] && [ "$nv" != "$ov" ]; then REASON[$s]=$(t 'a new image (%s → %s)' "${ov:-?}" "${nv:-?}"); fi
        elif [ -n "${hashes[$s]:-}" ]; then
            hc=$(ctr_field "$s" '{{index .Config.Labels "com.docker.compose.config-hash"}}' || true)
            if [ -n "$hc" ] && [ "$hc" != "${hashes[$s]}" ]; then
                CHANGED+=("$s")
                REASON[$s]=$(t 'a new configuration (docker-compose.yml, .env or docker/)')
            fi
        fi
    done
    # core-prepare runs once and ends, and `docker container prune` (or `docker system prune`)
    # removes it then. Missing while nothing else changed, it is no change: the migrations of this
    # image already ran, and the next start creates it again. Otherwise apply would stop the ECC
    # for minutes only to create it.
    if [ "${#CHANGED[@]}" -eq 1 ] && [ "${CHANGED[0]}" = "$PREPARE_SVC" ] && [ -z "$(ctr_id "$PREPARE_SVC")" ]; then
        CHANGED=()
    fi
}

# apply: which tag CORE_VERSION should have. Within the line by default; a newer line only with a
# yes (ask_no: --yes keeps the line) or with --to. Sets TARGET_TAG, empty to keep the tag.
TARGET_TAG=""
choose_target() {
    local want
    TARGET_TAG=""
    if ! line_info_live; then
        if [ -n "$TO_TAG" ]; then
            bad 'Cannot read the versions in the registry (%s): cannot move to %s.' "$(reg_why)" "$TO_TAG"
            return 1
        fi
        [ -z "$CUR_LINE" ] || info 'The list of versions in the registry cannot be read; the tag stays %s.' "$CUR_TAG"
        return 0
    fi
    info 'ECC %s: line %s (CORE_VERSION=%s:%s in .env); the newest in the line: %s.' \
        "${OLD_VERSION:-?}" "$CUR_LINE" "$CORE_REPO" "$CUR_TAG" "${LINE_LATEST:-?}"
    if [ -n "$TO_TAG" ]; then
        if ! grep -qxF -- "$TO_TAG" "$TMPD/tags"; then
            bad 'The registry has no %s:%s.' "$CORE_REPO" "$TO_TAG"
            return 1
        fi
        want=${TO_TAG#v}
        # A line older than this one, or a fixed version older than the one running.
        if { [[ "$want" == *.*.* ]] && [ -n "$OLD_VERSION" ] && version_lt "$want" "$OLD_VERSION"; } ||
            { [[ "$want" != *.*.* ]] && version_lt "$want" "$CUR_LINE"; }; then
            bad '%s is older than the ECC that runs (%s): an older version does not start on the database of a newer one. To go back: %s' \
                "$TO_TAG" "${OLD_VERSION:-$CUR_TAG}" 'sudo ./bin/update.sh rollback'
            return 1
        fi
        [ "$TO_TAG" = "$CUR_TAG" ] || TARGET_TAG=$TO_TAG
        [ -z "$TARGET_TAG" ] || info 'Moving ECC to %s (--to).' "$TO_TAG"
        return 0
    fi
    if [ -n "$NEXT_LINE" ]; then
        warn 'There is a new line %s%s.' "$NEXT_LINE" "$(next_latest_txt)"
        info 'Moving to a new line migrates the database; going back is possible only from a backup (this script makes it).'
        if ask_no 'Move ECC from line %s to line %s?' "$CUR_LINE" "$NEXT_LINE"; then
            # The same style as before: a line follows its releases, a fixed version stays fixed.
            if [ -n "$CUR_PIN" ] && [ -n "$NEXT_LATEST" ]; then TARGET_TAG="v${NEXT_LATEST}"; else TARGET_TAG="v${NEXT_LINE}"; fi
            return 0
        fi
        info 'The line stays %s: it updates only within it (%s.x).' "$CUR_LINE" "$CUR_LINE"
    fi
    if [ -n "$CUR_PIN" ] && [ -n "$LINE_LATEST" ] && version_lt "$CUR_PIN" "$LINE_LATEST"; then
        if ask_yes 'CORE_VERSION is fixed at v%s. Bring it to v%s, the newest in line %s?' "$CUR_PIN" "$LINE_LATEST" "$CUR_LINE"; then
            TARGET_TAG="v${LINE_LATEST}"
        fi
    fi
    return 0
}

# CORE_VERSION=<repository>:<tag> in .env gets the tag NEW; only the tag changes, and the file keeps
# its owner and mode. The .env from before stays in the update's folder (abort_update puts it back).
set_core_tag() {
    local new=$1
    if ! grep -q '^CORE_VERSION=' .env 2>/dev/null; then
        bad '.env has no CORE_VERSION key: cannot change the ECC version.'
        return 1
    fi
    cp -p .env "$UPD_DIR/env-before-tag"
    sed -E "s#^(CORE_VERSION=[\"']?[^\"'[:space:]]*:)[^\"'[:space:]]+#\1${new}#" .env >"$TMPD/env.new"
    cat "$TMPD/env.new" >.env
    if ! ecc_roles_reset || { parse_ref "$CORE_IMAGE" && [ "$REG_TAG" != "$new" ]; }; then
        cat "$UPD_DIR/env-before-tag" >.env
        ecc_roles_reset || true
        bad 'Could not write %s into CORE_VERSION; .env stayed as it was.' "$new"
        return 1
    fi
    upd_set TAG_FROM "$CUR_TAG"
    upd_set TAG_TO "$new"
    ok 'CORE_VERSION=%s:%s in .env (it was %s); the file from before: %s' "$CORE_REPO" "$new" "$CUR_TAG" "$UPD_DIR/env-before-tag"
    return 0
}

check_docker_space() {
    local d free
    d=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null) || return 0
    free=$(df -Pk "$d" 2>/dev/null | awk 'NR==2{print $4}') || return 0
    [ -n "$free" ] || return 0
    if [ "$free" -lt "$MIN_DOCKER_FREE_KB" ]; then
        warn 'Only %s are free on %s; the new images can take a few hundred MB.' "$(human_kb "$free")" "$d"
        ask_no 'Continue anyway?' || return 1
    fi
    return 0
}

show_state_brief() {
    printf '\n'
    info 'The containers now:'
    docker compose ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' 2>/dev/null | indent || true
}

# ---------------------------------------------------------------------------------------------
# Rollback

# Puts back what DIR (an update's state folder) saved: the configuration files, the images the
# services ran and, with WITH_DATA=1, the volumes from that update's backup. Checks everything it
# needs before it stops anything. Returns 1 when something fails; the ECC then stays stopped or
# in maintenance.
do_rollback() {
    local dir=$1 with_data=$2 s ref id ver tag bts bdir vol f missing=0
    bts=$(upd_get "$dir" BACKUP_TS)
    bdir=$(upd_get "$dir" BACKUP_DIR)

    while IFS=$'\t' read -r s ref id ver tag; do
        [ -n "$ref" ] && [ -n "$tag" ] || continue
        if ! docker image inspect "$tag" >/dev/null 2>&1; then
            bad 'The image from before is missing for %s: %s' "$s" "$tag"
            missing=1
        fi
    done <"$dir/images.tsv"
    [ "$missing" = 0 ] || return 1
    if [ "$with_data" = 1 ]; then
        for vol in app db; do
            f="${vol}-${bts}.tar.gz"
            if [ ! -f "$bdir/$bts/$f" ]; then
                bad 'The archive %s is missing.' "$bdir/$bts/$f"
                return 1
            fi
            spin_run 'Checking %s (gzip and tar)...' "$f" -- archive_ok "$bdir/$bts" "$f" || return 1
        done
        ok 'The archives of the backup %s are whole.' "$bts"
    fi

    if ecc_any_running; then
        maint_on || true
        maint_wait_quiet 60 || true
    fi
    stack_stop || return 1

    for f in docker-compose.yml .env; do
        if [ -f "$dir/config/$f" ] && ! cmp -s "$dir/config/$f" "$f"; then
            cp -p "$dir/config/$f" "$f"
            info '%s: put back as it was before the update.' "$f"
        fi
    done
    if [ -d "$dir/config/docker" ] && ! diff -r -q "$dir/config/docker" docker >/dev/null 2>&1; then
        rm -rf docker
        cp -a "$dir/config/docker" docker
        info '%s: put back as it was before the update.' 'docker/'
    fi
    if ! ecc_roles_reset; then
        bad 'The docker-compose.yml from before cannot be read.'
        return 1
    fi

    while IFS=$'\t' read -r s ref id ver tag; do
        [ -n "$ref" ] && [ -n "$tag" ] || continue
        if ! docker tag "$tag" "$ref" >/dev/null 2>&1; then
            bad 'Cannot put back the image %s.' "$ref"
            return 1
        fi
    done <"$dir/images.tsv"
    ok 'The images from before are back.'

    if [ "$with_data" = 1 ]; then
        for vol in app db; do
            spin_run 'Restoring the volume %s <- %s...' "${PROJECT}_${vol}" "$bdir/$bts/${vol}-${bts}.tar.gz" -- \
                volume_restore "$vol" "$bdir/$bts" "${vol}-${bts}.tar.gz" || return 1
        done
        ok 'The data from the backup %s is restored.' "$bts"
    fi

    say 'Starting the version from before (in maintenance)...'
    stack_start_in_maintenance up || return 1
    if [ "$(upd_get "$dir" WAS_MAINT)" = on ]; then
        info 'ECC was in maintenance before the update; it stays in maintenance.'
    else
        maint_finish || return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------------------------
# apply

# abort_update FORMAT [ARGS...]: nothing of the ECC changed. The update stopped before the stack
# was stopped, or backup.sh started the old stack again after its own failure. The reason goes to
# history.log in English and to the screen in the chosen language.
abort_update() {
    local fmt=$1 why_en why
    shift
    # shellcheck disable=SC2059 # the format is the message
    printf -v why_en -- "$fmt" "$@"
    why=$(t "$fmt" "$@")
    HANDLING=1
    PHASE=aborted
    _ui_spin_kill
    if [ -n "$UPD_DIR" ] && [ -f "$UPD_DIR/images.tsv" ]; then
        # The version chosen in .env goes back too: nothing of it reached the ECC.
        if [ -f "$UPD_DIR/env-before-tag" ] && ! cmp -s "$UPD_DIR/env-before-tag" .env; then
            cat "$UPD_DIR/env-before-tag" >.env && info '.env is back as it was (CORE_VERSION).'
        fi
        repoint_running "$UPD_DIR"
        drop_rollback_tags "$TS"
        upd_set STATUS aborted
        upd_set ABORTED "$why_en"
    fi
    ecc_log "update ${TS}: stopped (${why_en}); ECC unchanged"
    if [ -n "$OLD_VERSION" ]; then
        warn 'The update stopped (%s). ECC runs as before, version %s.' "$why" "$OLD_VERSION"
    else
        warn 'The update stopped (%s). ECC runs as before.' "$why"
    fi
    lang_hint
    ui_summary
}

# The update was started by the package of before the languages (it spoke Romanian, so this one
# goes on in Romanian): the next commands speak English unless the client keeps Romanian. Said at
# every end but a failure, where it would hide what matters.
lang_hint() {
    [ "${UI_LANG_FROM:-}" != resume ] ||
        info 'From this version the messages are in English by default; to keep Romanian: %s' 'sudo ./bin/lang.sh ro'
}

# fail_update FORMAT [ARGS...]: after the stack was stopped for the update. Keeps the ECC in
# maintenance, says what failed and offers the rollback. Ends the script with 1.
fail_update() {
    local fmt=$1 what_en what choice=no wd=0
    shift
    # shellcheck disable=SC2059 # the format is the message
    printf -v what_en -- "$fmt" "$@"
    what=$(t "$fmt" "$@")
    HANDLING=1
    PHASE=failed
    _ui_spin_kill
    printf '\n'
    bad 'The update failed at: %s.' "$what"
    upd_set STATUS failed
    upd_set FAILED_AT "$what_en"
    ecc_log "update ${TS}: FAILED at ${what_en} (ECC ${OLD_VERSION:-?} → ${NEW_VERSION:-?})"
    if ctr_running "$KV_SVC"; then maint_on >/dev/null 2>&1 || true; fi
    show_state_brief
    info 'Full diagnosis: %s' 'sudo ./bin/diag.sh'
    printf '\n'
    if [ -n "$BACKUP_TS" ] && [ -z "$MAINT_ENDED_AT" ]; then
        info 'ECC took no request since the backup (it stayed in maintenance): going back loses nothing.'
        if ask_yes 'Go back to the version from before (ECC %s: the images, the configuration and the data from the backup %s)?' \
            "${OLD_VERSION:-?}" "$BACKUP_TS"; then choice=data; fi
    elif [ -n "$BACKUP_TS" ]; then
        warn 'ECC left maintenance at %s and could take requests; restoring the backup %s loses them.' "$MAINT_ENDED_AT" "$BACKUP_TS"
        if ask_no 'Go back to the version from before (ECC %s), with the data from the backup %s?' "${OLD_VERSION:-?}" "$BACKUP_TS"; then
            choice=data
        fi
    else
        warn 'Without a backup, going back puts back the images and the configuration, not the data.'
        if ask_yes 'Go back to the images from before (ECC %s)?' "${OLD_VERSION:-?}"; then choice=images; fi
    fi
    if [ "$choice" = no ]; then
        warn 'ECC stays in maintenance, with the new version half started or stopped.'
        info 'Later: %s   or, after a fix: %s' "sudo ./bin/update.sh rollback ${TS}" 'sudo ./bin/update.sh maintenance off'
        ui_summary
        exit 1
    fi
    step 'Rollback'
    trap '' INT
    if [ "$choice" = data ]; then wd=1; fi
    if do_rollback "$UPD_DIR" "$wd"; then
        upd_set STATUS rolled-back
        ecc_log "update ${TS}: rollback OK, ECC ${OLD_VERSION:-?}"
        ok 'ECC runs the version from before again (%s).' "${OLD_VERSION:-?}"
        info 'The package (the scripts) stays at the new version; the ECC configuration is the one from before.'
        info 'For support (%s): the output above and %s' 'support@fiscalpartner.md' "$ECC_HISTORY"
    else
        upd_set STATUS rollback-failed
        ecc_log "update ${TS}: rollback FAILED"
        bad 'The rollback did not succeed; ECC stays stopped or in maintenance.'
        info 'Diagnosis: %s   Help: %s' 'sudo ./bin/diag.sh' 'support@fiscalpartner.md'
    fi
    ui_summary
    exit 1
}

apply_exit() {
    local rc=$?
    _ui_spin_kill
    if [ "$HANDLING" = 0 ]; then
        case "$PHASE" in
            prepare | backup) abort_update 'interrupted (code %s)' "$rc" ;;
            stopping)
                HANDLING=1
                warn 'Interrupted while stopping; starting ECC again, unchanged...'
                stack_start_in_maintenance start && maint_finish || true
                abort_update 'interrupted while stopping (code %s)' "$rc"
                ;;
            stopped | starting | checked | finishing) fail_update 'an unexpected error (code %s)' "$rc" ;;
        esac
    fi
    tmp_clean
}

cmd_apply() {
    local resumed=0 pkg_rc=0 before s t0 tdown=0 keep=0 do_backup=1 now secs name steps i
    load_stack
    ecc_lock
    tmp_init
    trap apply_exit EXIT
    trap 'exit 130' INT TERM

    if [ -n "${ECC_UPDATE_TS:-}" ] && [ -d "$UPDATES_DIR/$ECC_UPDATE_TS" ]; then
        TS=$ECC_UPDATE_TS
        resumed=1
        # The time and the steps of the older version of this script, for the durations at the end.
        if [[ "${ECC_UPDATE_T0:-}" =~ ^[0-9]+$ ]]; then
            printf -v now '%(%s)T' -1
            SECONDS=$((now - ECC_UPDATE_T0))
            UI_T0=0
        fi
        while IFS=$'\t' read -r secs name; do
            [ -n "$name" ] || continue
            UI_STEP_NAMES+=("$name")
            UI_STEP_SECS+=("$secs")
        done <<<"${ECC_UPDATE_STEPS:-}"
    else
        TS=$(date +%Y%m%d-%H%M%S)
        while [ -e "$UPDATES_DIR/$TS" ]; do
            sleep 1
            TS=$(date +%Y%m%d-%H%M%S)
        done
    fi
    unset ECC_UPDATE_TS ECC_UPDATE_T0 ECC_UPDATE_STEPS
    UPD_DIR="$UPDATES_DIR/$TS"

    ui_title 'ECC: update'
    if [ "$(ctr_state "$PREPARE_SVC")" = running ]; then
        die 'core-prepare runs: a database migration is in progress. Wait until it ends (%s), then run this again.' 'sudo ./bin/diag.sh watch'
    fi

    PHASE=prepare
    if [ "$resumed" = 0 ]; then
        step '1. The state now, for the rollback'
        # About 30 docker calls (10-15 s): the live line shows it is working.
        spin_start 'Saving the state now: the configuration and the images that run...'
        snapshot_state
        spin_stop -
        ok 'Saved in %s/ (ECC %s; the images that run are kept as ecc-rollback/%s).' "$UPD_DIR" "${OLD_VERSION:-?}" "$PROJECT"
    else
        OLD_VERSION=$(upd_get "$UPD_DIR" OLD_VERSION)
        info 'Continuing the update %s with the new version of the script.' "$TS"
    fi

    if [ "$SKIP_GIT" = 0 ]; then
        step '2. The package (GitHub)'
        spin_start 'Asking GitHub about the package...'
        pkg_short || pkg_rc=$?
        spin_stop -
        case "$pkg_rc" in
            0) ok '%s' "$PKG_LINE" ;;
            3) info '%s' "$PKG_LINE" ;;
            10)
                warn '%s' "$PKG_LINE"
                before=$(git_head)
                if "$ROOT/bin/git-update.sh"; then
                    if [ "$(git_head)" != "$before" ]; then
                        upd_set GIT_NEW "$(git_head)"
                        info 'Continuing with the new version of this script...'
                        _ui_spin_kill
                        _ui_step_close
                        steps=""
                        for i in "${!UI_STEP_NAMES[@]}"; do steps+="${UI_STEP_SECS[$i]}"$'\t'"${UI_STEP_NAMES[$i]}"$'\n'; done
                        printf -v now '%(%s)T' -1
                        tmp_clean
                        trap - EXIT INT TERM
                        export ECC_UPDATE_TS="$TS" ECC_UPDATE_T0=$((now - SECONDS + UI_T0)) ECC_UPDATE_STEPS="$steps"
                        exec "$SELF" apply --skip-git ${CMD_ARGS[@]+"${CMD_ARGS[@]}"}
                    fi
                elif ! ask_yes 'The package was not updated (see above). Continue with the ECC images?'; then
                    abort_update 'the package could not be updated'
                    exit 1
                fi
                ;;
            *)
                warn '%s' "$PKG_LINE"
                if ! ask_yes 'The package cannot be checked. Continue with the ECC images?'; then
                    abort_update 'the package could not be checked'
                    exit 1
                fi
                ;;
        esac
    fi

    step '3. The ECC version'
    if ! choose_target; then
        abort_update 'the requested version cannot be used'
        exit 1
    fi
    if [ -n "$TARGET_TAG" ] && ! set_core_tag "$TARGET_TAG"; then
        abort_update 'CORE_VERSION could not be changed'
        exit 1
    fi

    step '4. The new images (ECC keeps running)'
    if ! check_docker_space; then
        abort_update 'little space on the disk'
        exit 1
    fi
    spin_start 'Pulling the images from %s...' "${REGISTRY_DOMAIN:-registry}"
    if ! docker compose pull -q >"$TMPD/pull.log" 2>&1 </dev/null; then
        spin_stop bad 'Pulling the images failed:'
        tail -n 6 "$TMPD/pull.log" | indent
        abort_update 'pulling the images failed'
        exit 1
    fi
    spin_stop ok 'The images are pulled.'
    # About 30 docker calls (10-15 s): the live line shows it is working.
    spin_start 'Comparing the new images with what runs now...'
    detect_changes
    spin_stop ok
    if [ "${#CHANGED[@]}" -eq 0 ]; then
        ok 'Nothing to apply: each service already runs the current image and configuration. ECC was not stopped.'
        [ -z "$NEXT_LINE" ] || [ -n "$TARGET_TAG" ] ||
            info 'The new line %s stays available: %s' "$NEXT_LINE" "sudo ./bin/update.sh apply --to v${NEXT_LINE}"
        drop_rollback_tags "$TS"
        rm -rf "${UPD_DIR:?}"
        PHASE="done"
        ecc_log "update: nothing to apply, ECC ${OLD_VERSION:-?}${NEXT_LINE:+ (the new line ${NEXT_LINE} not applied)}"
        lang_hint
        ui_summary
        exit 0
    fi
    NEW_VERSION=$(img_version "$CORE_IMAGE" || true)
    upd_set NEW_VERSION "$NEW_VERSION"

    step '5. What changes'
    if [ -n "$NEW_VERSION" ] && [ "$NEW_VERSION" != "$OLD_VERSION" ]; then
        info '%s' "ECC ${OLD_VERSION:-?} → ${NEW_VERSION}${TARGET_TAG:+ (CORE_VERSION ${CUR_TAG} → ${TARGET_TAG})}"
    fi
    for s in "${CHANGED[@]}"; do info '%s: %s' "$s" "${REASON[$s]}"; done
    if ! ecc_any_running && ! ask_yes 'ECC does not run now. Update it and start it?'; then
        abort_update 'ECC did not run and was not started'
        exit 0
    fi
    if [ "$NO_BACKUP" = 1 ]; then
        do_backup=0
        warn 'No backup (--no-backup): on an error the old images can come back, not the data from before.'
    elif ! ask_yes 'Make a backup first (recommended: on an error it goes back without losses)?'; then
        do_backup=0
    fi
    printf '\n'
    if [ "$do_backup" = 1 ]; then
        info 'Next: a backup in %s/, the new version started in maintenance (the database migration, the services), checks, the end of maintenance.' "${BACKUP_DIR}/${TS}"
    else
        info 'Next: the stop, the new version started in maintenance (the database migration, the services), checks, the end of maintenance.'
    fi
    info 'ECC takes no requests (it answers 503) while they run, usually a few minutes.'
    if ! ask_yes 'Start the update now?'; then
        abort_update 'stopped before it began'
        exit 0
    fi

    t0=$SECONDS
    if [ "$do_backup" = 1 ]; then
        step '6. Backup (ECC enters maintenance and stops)'
        PHASE=backup
        if ! ECC_BACKUP_TIMESTAMP="$TS" "$ROOT/bin/backup.sh" --leave-stopped -d "$BACKUP_DIR"; then
            bad 'The backup did not succeed; the update did NOT begin.'
            abort_update 'the backup failed'
            exit 1
        fi
        BACKUP_TS=$TS
        upd_set BACKUP_TS "$TS"
        upd_set BACKUP_DIR "$(cd "$BACKUP_DIR" && pwd)"
    else
        step '6. Maintenance and stop (no backup)'
        PHASE=stopping
        if ecc_any_running; then
            maint_on || warn 'Could not put ECC into maintenance; stopping it directly.'
            maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" || info 'Going on: at the stop each service still has 60 s to finish.'
        fi
        if ! stack_stop; then
            HANDLING=1
            stack_start_in_maintenance start && maint_finish || true
            abort_update 'ECC did not stop'
            exit 1
        fi
    fi
    PHASE=stopped
    upd_set STATUS applying

    step '7. Starting the new version (in maintenance)'
    PHASE=starting
    stack_start_in_maintenance up || fail_update 'starting the new version'
    NEW_VERSION=$(running_version)
    upd_set NEW_VERSION "$NEW_VERSION"
    ok 'ECC %s runs in maintenance and passed the checks.' "${NEW_VERSION:-?}"

    step '8. The end of maintenance'
    PHASE=checked
    # Kept on by this update (not on before it): the history says so, as `maintenance on` does,
    # so that ecc-diag and the next person see a maintenance set on purpose, by whom and when, and
    # not a flag left behind. ecc-diag reads exactly the text «maintenance on»: keep it as it is.
    if [ "$(upd_get "$UPD_DIR" WAS_MAINT)" = on ]; then
        info 'ECC was in maintenance before the update; it stays in maintenance.'
        keep=1
    elif [ "$KEEP_MAINT" = 1 ]; then
        info 'ECC stays in maintenance (--keep-maintenance).'
        keep=1
        ecc_log "maintenance on"
    elif ! ask_yes 'Take ECC out of maintenance now?'; then
        keep=1
        ecc_log "maintenance on"
    fi
    if [ "$keep" = 1 ]; then
        upd_set MAINT_KEPT 1
    else
        PHASE=finishing
        tdown=$((SECONDS - t0))
        maint_finish || fail_update 'the checks after the end of maintenance'
        upd_set MAINT_ENDED_AT "$MAINT_ENDED_AT"
    fi

    PHASE="done"
    upd_set STATUS ok
    upd_set FINISHED "$(date '+%Y-%m-%d %H:%M:%S %z')"
    ecc_log "update ${TS}: OK, ECC ${OLD_VERSION:-?} → ${NEW_VERSION:-?}${BACKUP_TS:+, backup ${BACKUP_TS}}, $(en_dur $((SECONDS - t0)))"
    prune_rollbacks

    ui_head 'Done'
    ok 'Updated: ECC %s → %s.' "${OLD_VERSION:-?}" "${NEW_VERSION:-?}"
    if [ "$keep" = 1 ]; then
        warn 'ECC is still in maintenance. After checking it: %s' 'sudo ./bin/update.sh maintenance off'
    else
        _ui_dur "$tdown"
        info 'ECC took no requests for %s.' "$UI_DUR"
    fi
    [ -z "$BACKUP_TS" ] || info 'Backup: %s/' "${BACKUP_DIR}/${BACKUP_TS}"
    info 'If you see a problem: %s   (it goes back to %s)' 'sudo ./bin/update.sh rollback' "${OLD_VERSION:-?}"
    lang_hint
    ui_summary
    exit 0
}

# ---------------------------------------------------------------------------------------------
# rollback

# The history shows maintenance ended by hand, or a restore, after TS: the ECC may have taken
# requests since, which restoring the backup of TS would lose.
maint_ended_since() {
    local since line when
    since=$(date -d "$(ts_human "$1")" +%s 2>/dev/null) || return 1
    [ -f "$ECC_HISTORY" ] || return 1
    while IFS= read -r line; do
        case "$line" in
            *" maintenance off" | *"restore "*": OK"*) ;;
            *) continue ;;
        esac
        when=$(date -d "${line:0:25}" +%s 2>/dev/null) || continue
        [ "$when" -gt "$since" ] && return 0
    done <"$ECC_HISTORY"
    return 1
}

cmd_rollback() {
    local ts=${POS[0]:-} dir st old new bts bdir wd=0 d safety=""
    [ "${#POS[@]}" -le 1 ] || die_code 64 'rollback takes at most one date-time.'
    load_stack
    ecc_lock
    tmp_init
    trap '_ui_spin_kill; tmp_clean' EXIT
    if [ -z "$ts" ]; then
        while read -r d; do
            case "$(upd_get "$UPDATES_DIR/$d" STATUS)" in
                ok | failed | rollback-failed)
                    ts=$d
                    break
                    ;;
            esac
        done < <(ls -1 "$UPDATES_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r || true)
        [ -n "$ts" ] || die 'Found no update to undo (see: %s).' './bin/update.sh history'
    fi
    dir="$UPDATES_DIR/$ts"
    [ -f "$dir/info.env" ] || die 'Cannot find the update %s in %s/ (see: %s).' "$ts" "$UPDATES_DIR" './bin/update.sh history'
    UPD_DIR=$dir
    TS=$ts
    st=$(upd_get "$dir" STATUS)
    old=$(upd_get "$dir" OLD_VERSION)
    new=$(upd_get "$dir" NEW_VERSION)
    bts=$(upd_get "$dir" BACKUP_TS)
    bdir=$(upd_get "$dir" BACKUP_DIR)
    case "$st" in
        rolled-back) die 'The update %s was already undone.' "$ts" ;;
        aborted | started) die 'The update %s did not change ECC (state: %s).' "$ts" "$st" ;;
    esac

    ui_title 'ECC: rollback'
    step 'Rollback to before the update of %s' "$(ts_human "$ts")"
    info 'Then: ECC %s → %s, state: %s. Now runs: %s' "${old:-?}" "${new:-?}" "$st" "$(running_version)"
    if [ -n "$bts" ] && [ -f "$bdir/$bts/db-${bts}.tar.gz" ]; then
        if [ "$st" != ok ] && [ -z "$(upd_get "$dir" MAINT_ENDED_AT)" ] && [ "$(maint_state)" != off ] &&
            ! maint_ended_since "$bts"; then
            info 'ECC did not leave maintenance after the backup %s: restoring the data loses nothing.' "$bts"
            if ask_yes 'Restore the data from the backup %s too?' "$bts"; then wd=1; fi
        else
            warn 'Restoring the data from the backup %s LOSES everything recorded in ECC after %s.' "$bts" "$(ts_human "$bts")"
            if ask_no 'Restore the data from the backup %s too?' "$bts"; then wd=1; fi
        fi
    else
        warn 'The backup of this update does not exist: going back to the images and the configuration only.'
    fi
    [ "$wd" = 1 ] ||
        warn 'Without the data, the old version starts on the database the new one left; if it does not start, restore a backup (%s).' './bin/restore.sh'
    if ! ask_yes 'Go back now to ECC %s? ECC takes no requests for a few minutes.' "${old:-?}"; then
        info 'Nothing was changed.'
        return 0
    fi
    if [ "$wd" = 1 ] && ask_yes 'Make a backup of the current state first?'; then
        safety=$(date +%Y%m%d-%H%M%S)
        while [ -e "${BACKUP_DIR}/${safety}" ]; do
            sleep 1
            safety=$(date +%Y%m%d-%H%M%S)
        done
        step 'Backup of the current state'
        if ! ECC_BACKUP_TIMESTAMP="$safety" "$ROOT/bin/backup.sh" --leave-stopped -d "$BACKUP_DIR"; then
            safety=""
            ask_no 'The backup did not succeed. Continue the rollback without it?' || die 'Rollback stopped; ECC runs as before.'
        fi
    fi
    step 'Rollback'
    trap '' INT
    if do_rollback "$dir" "$wd"; then
        upd_set STATUS rolled-back
        if [ "$wd" = 1 ]; then d=", data from the backup ${bts}"; else d=", no data"; fi
        ecc_log "rollback ${ts}: OK, ECC ${new:-?} → ${old:-?}${d}${safety:+, the state before: backup ${safety}}"
        ok 'ECC runs the version from before the update %s (%s).' "$ts" "${old:-?}"
        [ -z "$safety" ] || info 'The state before the rollback: backup %s/' "${BACKUP_DIR}/${safety}"
        ui_summary
        return 0
    fi
    upd_set STATUS rollback-failed
    ecc_log "rollback ${ts}: FAILED"
    bad 'The rollback did not succeed; ECC stays stopped or in maintenance.'
    [ -z "$safety" ] || info 'The state before the rollback: backup %s/ (%s)' "${BACKUP_DIR}/${safety}" './bin/restore.sh'
    info 'Diagnosis: %s   Help: %s' 'sudo ./bin/diag.sh' 'support@fiscalpartner.md'
    ui_summary
    return 1
}

# ---------------------------------------------------------------------------------------------
# maintenance, history

maint_status() {
    local m holders
    # A live line under the results: the API and Redis are asked inside their containers (5-10 s).
    spin_start 'Reading the maintenance state, the API and the background services...'
    m=$(maint_state)
    case "$m" in
        on) warn 'ECC is in maintenance: requests get 503.' ;;
        off) ok 'ECC is not in maintenance.' ;;
        *) info 'The maintenance state cannot be read: Redis (%s) does not run or does not answer.' "$KV_SVC" ;;
    esac
    if ctr_running "$HTTP_SVC"; then
        info 'API: /api/health %s; the POS API (/api/sp/v1/status) %s, 503 means maintenance.' "$(http_health)" "$(http_pos_status)"
    else
        info 'The API (%s) does not run.' "$HTTP_SVC"
    fi
    holders=$(leader_holders | tr '\n' ' ')
    holders=${holders% }
    if [ -n "$holders" ]; then
        info 'Background services at work: %s' "$holders"
    else
        info 'No background service is at work.'
    fi
    [ "$(ctr_state "$PREPARE_SVC")" != running ] || warn 'core-prepare runs: the database migration is in progress.'
    spin_stop -
}

cmd_maintenance() {
    local sub=${POS[0]:-status}
    [ "${#POS[@]}" -le 1 ] || die_code 64 'Use: %s' 'maintenance on|off|status'
    load_stack
    case "$sub" in
        status)
            step 'ECC maintenance'
            maint_status
            ;;
        on)
            ecc_lock
            step 'ECC enters maintenance'
            maint_on || exit 1
            maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" || true
            ecc_log "maintenance on"
            info 'To end the maintenance: %s' 'sudo ./bin/update.sh maintenance off'
            step_end
            ;;
        off)
            ecc_lock
            step 'ECC leaves maintenance'
            if [ "$(maint_state)" = off ]; then
                ok 'ECC is not in maintenance.'
                return 0
            fi
            if ! maint_finish; then
                ecc_log "maintenance off: the checks FAILED"
                step_end
                exit 1
            fi
            ecc_log "maintenance off"
            step_end
            ;;
        *) die_code 64 'Use: %s' 'maintenance on|off|status' ;;
    esac
}

cmd_history() {
    local n=${POS[0]:-20}
    [[ "$n" =~ ^[0-9]+$ ]] || die_code 64 'history N: N is a number.'
    if [ ! -f "$ECC_HISTORY" ]; then
        info 'No operation recorded yet (%s).' "$ECC_HISTORY"
        return 0
    fi
    tail -n "$n" "$ECC_HISTORY"
}

# ---------------------------------------------------------------------------------------------

main() {
    local rc=0
    case "$CMD" in
        help) usage ;;
        check)
            [ "${#POS[@]}" -eq 0 ] || die_code 64 'check takes no arguments: %s' "${POS[*]}"
            trap '_ui_spin_kill; tmp_clean' EXIT
            cmd_check || rc=$?
            exit "$rc"
            ;;
        apply)
            [ "${#POS[@]}" -eq 0 ] || die_code 64 'apply takes no arguments: %s' "${POS[*]}"
            cmd_apply
            ;;
        rollback) cmd_rollback ;;
        maintenance) cmd_maintenance ;;
        history) cmd_history ;;
    esac
}

main
