#!/bin/bash
#
# Checks and applies the updates of this ECC: its images in the registry and this package on
# GitHub. Its messages are in Romanian, for the people who run it at the client.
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
#      new version of this script (ECC_UPDATE_TS carries the state folder over);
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
    cat <<EOF
Utilizare: sudo ./bin/update.sh [comandă] [opțiuni]

Verifică și aplică actualizările acestui ECC: imaginile din registry și pachetul de pe
GitHub. Fără comandă doar verifică: nu descarcă imagini, nu oprește și nu schimbă nimic.

Comenzi:
  check                 verifică versiunea de acum și ultima disponibilă (implicit)
  apply                 actualizează: backup, mentenanță, migrare, verificări; la o eroare
                        oferă revenirea la versiunea de dinainte
  rollback [DATA-ORA]   revine la starea de dinainte de o actualizare (implicit ultima)
  maintenance on|off|status
                        mentenanța ECC: cererile primesc 503, serviciile de fundal se opresc
  backup [opțiuni]      backup, la fel ca ./bin/backup.sh
  restore [opțiuni]     restaurare, la fel ca ./bin/restore.sh
  history [N]           ultimele N operații (implicit 20)
  help                  acest mesaj

Versiunea ECC (eticheta CORE_VERSION din .env, de exemplu efiscal/md/sp:v1.1):
  apply actualizează implicit doar în linia de acum (v1.1 → ultima v1.1.x). Când în
  registry există o linie nouă (v1.2), apply întreabă dacă treceți la ea (implicit NU;
  --yes nu schimbă linia). Trecerea migrează baza de date: înapoi doar din backup.

Opțiuni:
  -y, --yes             fără întrebări: se ia răspunsul implicit la fiecare
  --to vX.Y             apply trece ECC la linia vX.Y (sau la versiunea fixă vX.Y.Z) fără să
                        mai întrebe de linie, de exemplu: sudo ./bin/update.sh apply --to v1.2
  --no-backup           apply fără backup (nerecomandat: la o eroare datele nu pot fi restaurate)
  -d, --dir FOLDER      unde sunt backup-urile (implicit ./backups sau variabila BACKUP_DIR)
  --keep-maintenance    apply lasă ECC în mentenanță la final (ieșire: maintenance off)
  --skip-git            nu verifică și nu actualizează pachetul de pe GitHub
  --no-color            fără culori

Coduri de ieșire: 0 la zi sau reușit; 10 există o actualizare (check); 1 a eșuat;
2 nu am putut verifica (registry, GitHub); 3 fără Docker, fără ECC sau fără .env aici;
64 argumente greșite.
EOF
}

# ---------------------------------------------------------------------------------------------
# Arguments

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
            printf 'EROARE: comandă necunoscută: %s\n\n' "$1" >&2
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
            [ -n "${2:-}" ] || die "$1 cere un folder." 64
            BACKUP_DIR=$2
            shift
            ;;
        --keep-maintenance) KEEP_MAINT=1 ;;
        --skip-git) SKIP_GIT=1 ;;
        --to | --to=*)
            if [ "$1" = --to ]; then
                [ -n "${2:-}" ] || die "--to cere o versiune, de exemplu --to v1.2" 64
                TO_TAG=$2
                shift
            else
                TO_TAG=${1#--to=}
            fi
            TO_TAG="v${TO_TAG#v}"
            [[ "$TO_TAG" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "--to ${TO_TAG}: versiunea se scrie vX.Y (o linie) sau vX.Y.Z (o versiune fixă)." 64
            ;;
        --no-color)
            export NO_COLOR=1
            ecc_ui_init
            ;;
        -h | --help) CMD=help ;;
        -*) die "opțiune necunoscută: $1 (vedeți ./bin/update.sh help)" 64 ;;
        *) POS+=("$1") ;;
    esac
    shift
done

# ---------------------------------------------------------------------------------------------
# Small helpers

fmt_dur() {
    local s=$1
    if [ "$s" -ge 60 ]; then printf '%d min %d s' $((s / 60)) $((s % 60)); else printf '%d s' "$s"; fi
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

# The ECC's version that runs: the label BUILD_VERSION of the HTTP service, else core-prepare's.
running_version() {
    local v
    v=$(ctr_version "$HTTP_SVC" || true)
    [ -n "$v" ] || v=$(ctr_version "$PREPARE_SVC" || true)
    printf '%s' "$v"
}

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

# Docker, compose, jq, .env and docker-compose.yml, with these messages and exit codes. .env is
# read in a subshell, for REGISTRY_DOMAIN only (see the header).
load_stack() {
    command -v docker >/dev/null 2>&1 || die "Docker nu este instalat pe acest server." 3
    docker info >/dev/null 2>&1 || die "Docker nu răspunde. Rulați cu sudo: sudo ./bin/update.sh ${CMD}" 3
    docker compose version >/dev/null 2>&1 || die "lipsește docker compose (pluginul Compose v2)." 3
    command -v jq >/dev/null 2>&1 || die "lipsește jq: dnf install jq   sau   apt install jq" 3
    command -v curl >/dev/null 2>&1 || die "lipsește curl: dnf install curl   sau   apt install curl" 3
    [ -f .env ] || die "lipsește fișierul .env din ${ROOT}." 3
    REGISTRY_DOMAIN=$(set +u; set -a; . ./.env >/dev/null 2>&1; printf '%s' "${REGISTRY_DOMAIN:-}") || REGISTRY_DOMAIN=""
    REGISTRY_DOMAIN=${REGISTRY_DOMAIN//$'\r'/}
    PROJECT=$(docker compose config --format json 2>/dev/null | jq -r '.name // empty') || PROJECT=""
    [ -n "$PROJECT" ] || die "docker-compose.yml nu poate fi citit. Verificați: docker compose config" 3
    ecc_roles || die "nu găsesc serviciile ECC în docker-compose.yml." 3
    [ -n "$CORE_IMAGE" ] || die "nu găsesc imaginea ECC (serviciul ${PREPARE_SVC}) în docker-compose.yml." 3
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
        000) printf 'nu răspunde în %s s' "$REG_TIMEOUT" ;;
        401 | 403) printf 'acces refuzat, HTTP %s' "$REG_CODE" ;;
        404) printf 'imaginea nu există acolo, HTTP 404' ;;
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
        if remote_info "$ref" "$want"; then
            rdig=$R_DIGEST
            rver=$R_VERSION
        fi
        if [ -z "$rdig" ]; then
            warn "${label}: nu pot citi registry-ul ($(reg_why))."
            IMG_UNKNOWN=1
        elif [ -z "$lid" ]; then
            warn "${label}: imaginea nu este descărcată pe acest server${rver:+; în registry: ${rver}}."
            IMG_UPDATE=1
            UPD_ITEMS+=("${label}: imagine de descărcat")
        elif ! grep -qxF -- "$rdig" <<<"$ldig"; then
            if [ "$want" = 1 ]; then
                if [ -n "$rver" ] && [ "$rver" = "$run_ver" ]; then
                    warn "${label}: rulează ${run_ver}; în registry este o imagine reconstruită a aceleiași versiuni."
                else
                    warn "${label}: rulează ${run_ver:-?}; în registry este ${rver:-o versiune nouă}."
                fi
                UPD_ITEMS+=("ECC ${run_ver:-?} → ${rver:-versiune nouă}")
            else
                warn "${label}: în registry este o imagine nouă."
                UPD_ITEMS+=("${label}: imagine nouă")
            fi
            IMG_UPDATE=1
        elif [ "${#stale[@]}" -gt 0 ]; then
            warn "${label}: versiunea nouă${lver:+ (${lver})} este descărcată, dar rulează încă cea veche în: ${stale[*]}."
            IMG_UPDATE=1
            UPD_ITEMS+=("${label}: de aplicat imaginea descărcată deja${lver:+ (${lver})}")
        else
            ok "${label}: la zi${run_ver:+, ${run_ver}}."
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

# check: the line, a fixed version behind its line, a newer line (an update that needs a yes).
check_lines() {
    if ! line_info; then
        [ -z "$CUR_LINE" ] || info "Lista versiunilor din registry nu poate fi citită ($(reg_why))."
        return 0
    fi
    if [ -n "$LINE_LATEST" ]; then
        info "Linia ${CUR_LINE}: ultima versiune publicată este ${LINE_LATEST}."
        if [ -n "$CUR_PIN" ] && version_lt "$CUR_PIN" "$LINE_LATEST"; then
            warn "CORE_VERSION din .env este fixat pe v${CUR_PIN}; apply vă propune ${LINE_LATEST}."
            IMG_UPDATE=1
            UPD_ITEMS+=("ECC ${CUR_PIN} → ${LINE_LATEST} (versiunea fixată în .env)")
        fi
    fi
    if [ -n "$NEXT_LINE" ]; then
        warn "Există linia nouă ${NEXT_LINE}${NEXT_LATEST:+ (ultima versiune ${NEXT_LATEST})}. Trecerea la ea se face doar cu confirmarea dvs."
        IMG_UPDATE=1
        UPD_ITEMS+=("linia nouă ${NEXT_LINE}${NEXT_LATEST:+ (${NEXT_LATEST})}: apply întreabă (implicit NU), sau direct: sudo ./bin/update.sh apply --to v${NEXT_LINE}")
        [ "$NEWER_LINES" = "$NEXT_LINE" ] || info "Linii noi în registry: ${NEWER_LINES}."
    fi
}

check_stack() {
    local s st n=0 nrun=0 code m last size ver age when bdir mnt_b free_b d mnt_d="" free_d=""
    local -a probs=()
    for s in "${ALL_SVCS[@]}"; do
        st=$(ctr_state "$s")
        if [ "$s" = "$PREPARE_SVC" ]; then
            case "$st" in
                exited) [ "$(ctr_exitcode "$s")" = 0 ] || probs+=("${s}: a eșuat (cod $(ctr_exitcode "$s"))") ;;
                running) probs+=("${s}: rulează, migrarea bazei de date este în curs") ;;
                absent) ;;
                *) probs+=("${s}: ${st}") ;;
            esac
            continue
        fi
        n=$((n + 1))
        if [ "$st" = running ]; then
            nrun=$((nrun + 1))
            if [ "$s" != "$HTTP_SVC" ] && [ "$(ctr_health "$s")" = unhealthy ]; then
                probs+=("${s}: rulează, dar nu este sănătos")
            fi
        else
            probs+=("${s}: ${st}")
        fi
    done
    if [ "$nrun" = "$n" ]; then
        ok "Rulează toate serviciile (${nrun} din ${n})."
    elif [ "$nrun" = 0 ]; then
        warn "ECC nu rulează: niciun serviciu pornit."
        probs=()
    else
        warn "Rulează ${nrun} din ${n} servicii."
    fi
    for s in "${probs[@]}"; do warn "$s"; done

    m=$(maint_state)
    [ "$m" != on ] || warn "ECC este în mentenanță: cererile primesc 503. Ieșire: sudo ./bin/update.sh maintenance off"
    if ctr_running "$HTTP_SVC"; then
        code=$(http_health)
        case "$code" in
            200) ok "API-ul răspunde (200)." ;;
            *) bad "API-ul nu răspunde (/api/health: ${code})." ;;
        esac
    fi

    last=$(ls -1 "$BACKUP_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort | tail -n 1) || last=""
    if [ -n "$last" ]; then
        size=$(du -sh "$BACKUP_DIR/$last" 2>/dev/null | cut -f1)
        ver=$(sed -n 's/^ECC_VERSION=//p' "$BACKUP_DIR/$last/config/ecc-info.env" 2>/dev/null | tail -n 1)
        age=$((($(date +%s) - $(date -d "$(ts_human "$last")" +%s 2>/dev/null || date +%s)) / 86400))
        case "$age" in
            0) when="azi" ;;
            1) when="ieri" ;;
            *) when="acum ${age} zile" ;;
        esac
        info "Ultimul backup: $(ts_human "$last") (${when})${ver:+, ECC ${ver}}, ${size:-?}, în ${BACKUP_DIR}/${last}/"
        [ "$age" -le 7 ] || warn "Ultimul backup are ${age} zile. Faceți unul: sudo ./bin/update.sh backup"
    else
        warn "Niciun backup în ${BACKUP_DIR}/. Faceți unul: sudo ./bin/update.sh backup"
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
            info "Spațiu liber: $(human_kb "$free_b") pe ${mnt_b} (backup-uri), $(human_kb "$free_d") pe ${mnt_d} (Docker)."
        else
            info "Spațiu liber: $(human_kb "$free_b") pe ${mnt_b} (backup-uri și Docker)."
        fi
        [ "${free_d:-$free_b}" -ge "$MIN_DOCKER_FREE_KB" ] ||
            warn "Sub 2 GB liberi pentru imagini noi pe ${mnt_d:-$mnt_b}."
    fi
}

cmd_check() {
    local pkg_rc=0 pkg_line="" upd=0 unk=0 it
    load_stack
    tmp_init
    ctr_cache_on
    printf '\n%sECC: verificarea actualizărilor%s  (%s, %s)\n' "$C_BLD" "$C_RST" "$(hostname 2>/dev/null || echo '?')" "$(date '+%Y-%m-%d %H:%M')"
    info "Folder: ${ROOT}   proiect Docker: ${PROJECT}"

    step "Pachetul (scripturile și configurația, de pe GitHub)"
    if [ "$SKIP_GIT" = 1 ]; then
        info "Nu îl verific (--skip-git)."
    else
        pkg_line=$("$ROOT/bin/git-update.sh" --short 2>&1) || pkg_rc=$?
        pkg_line=$(printf '%s\n' "$pkg_line" | tail -n 1)
        case "$pkg_rc" in
            0) ok "$pkg_line" ;;
            10)
                warn "$pkg_line"
                upd=1
                UPD_ITEMS+=("pachetul: ${pkg_line}")
                ;;
            3) info "$pkg_line" ;;
            *)
                bad "$pkg_line"
                unk=1
                ;;
        esac
    fi

    step "Imaginile (registry: ${REGISTRY_DOMAIN:-?})"
    check_images
    [ "$IMG_UPDATE" = 0 ] || upd=1
    [ "$IMG_UNKNOWN" = 0 ] || unk=1

    step "Starea ECC"
    check_stack

    step "Rezultat"
    if [ "$upd" = 1 ]; then
        warn "Există o actualizare:"
        for it in "${UPD_ITEMS[@]}"; do printf '      - %s\n' "$it"; done
        printf '    Aplicați-o (backup, mentenanță, verificări, rollback la eroare):\n        sudo ./bin/update.sh apply\n'
        return 10
    fi
    if [ "$unk" = 1 ]; then
        warn "Nu am putut verifica tot (vedeți mai sus); ce am putut verifica este la zi."
        return 2
    fi
    ok "ECC este la zi."
    return 0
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
    for t in "${tss[@]}"; do
        n=$((n + 1))
        [ "$n" -le "$KEEP_ROLLBACKS" ] || drop_rollback_tags "$t"
    done
    n=0
    mapfile -t dirs < <(ls -1 "$UPDATES_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r || true)
    for d in "${dirs[@]}"; do
        n=$((n + 1))
        [ "$n" -le "$KEEP_UPDATE_DIRS" ] || rm -rf "${UPDATES_DIR:?}/${d}"
    done
}

# Each service whose container would change: a new image, a new configuration (compose's config
# hash), or no container yet. CHANGED and REASON.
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
            REASON[$s]="containerul nu există încă"
        elif [ -n "$newid" ] && [ "$newid" != "$curid" ]; then
            nv=$(img_version "$ref" || true)
            ov=$(ctr_version "$s" || true)
            CHANGED+=("$s")
            REASON[$s]="imagine nouă"
            if [ -n "$nv$ov" ] && [ "$nv" != "$ov" ]; then REASON[$s]="imagine nouă (${ov:-?} → ${nv:-?})"; fi
        elif [ -n "${hashes[$s]:-}" ]; then
            hc=$(ctr_field "$s" '{{index .Config.Labels "com.docker.compose.config-hash"}}' || true)
            if [ -n "$hc" ] && [ "$hc" != "${hashes[$s]}" ]; then
                CHANGED+=("$s")
                REASON[$s]="configurație nouă (docker-compose.yml, .env sau docker/)"
            fi
        fi
    done
}

# apply: which tag CORE_VERSION should have. Within the line by default; a newer line only with a
# yes (ask_no: --yes keeps the line) or with --to. Sets TARGET_TAG, empty to keep the tag.
TARGET_TAG=""
choose_target() {
    local want
    TARGET_TAG=""
    if ! line_info; then
        if [ -n "$TO_TAG" ]; then
            bad "Nu pot citi versiunile din registry ($(reg_why)): nu pot trece la ${TO_TAG}."
            return 1
        fi
        [ -z "$CUR_LINE" ] || info "Lista versiunilor din registry nu poate fi citită; rămân pe eticheta ${CUR_TAG}."
        return 0
    fi
    info "ECC ${OLD_VERSION:-?}: linia ${CUR_LINE} (CORE_VERSION=${CORE_REPO}:${CUR_TAG} în .env); ultima din linie: ${LINE_LATEST:-?}."
    if [ -n "$TO_TAG" ]; then
        if ! grep -qxF -- "$TO_TAG" "$TMPD/tags"; then
            bad "În registry nu există ${CORE_REPO}:${TO_TAG}."
            return 1
        fi
        want=${TO_TAG#v}
        # A line older than this one, or a fixed version older than the one running.
        if { [[ "$want" == *.*.* ]] && [ -n "$OLD_VERSION" ] && version_lt "$want" "$OLD_VERSION"; } ||
            { [[ "$want" != *.*.* ]] && version_lt "$want" "$CUR_LINE"; }; then
            bad "${TO_TAG} este mai veche decât ECC de acum (${OLD_VERSION:-$CUR_TAG}): o versiune mai veche nu pornește pe baza de date a uneia mai noi. Pentru înapoi: sudo ./bin/update.sh rollback"
            return 1
        fi
        [ "$TO_TAG" = "$CUR_TAG" ] || TARGET_TAG=$TO_TAG
        [ -z "$TARGET_TAG" ] || info "Trec ECC la ${TO_TAG} (--to)."
        return 0
    fi
    if [ -n "$NEXT_LINE" ]; then
        warn "Există linia nouă ${NEXT_LINE}${NEXT_LATEST:+ (ultima versiune ${NEXT_LATEST})}."
        info "Trecerea la o linie nouă migrează baza de date; înapoi se poate reveni doar din backup (îl face acest script)."
        if ask_no "Treceți ECC de la linia ${CUR_LINE} la linia ${NEXT_LINE}?"; then
            # The same style as before: a line follows its releases, a fixed version stays fixed.
            if [ -n "$CUR_PIN" ] && [ -n "$NEXT_LATEST" ]; then TARGET_TAG="v${NEXT_LATEST}"; else TARGET_TAG="v${NEXT_LINE}"; fi
            return 0
        fi
        info "Rămâne linia ${CUR_LINE}: se actualizează doar în cadrul ei (${CUR_LINE}.x)."
    fi
    if [ -n "$CUR_PIN" ] && [ -n "$LINE_LATEST" ] && version_lt "$CUR_PIN" "$LINE_LATEST"; then
        if ask_yes "CORE_VERSION este fixat pe v${CUR_PIN}. Îl aduc la v${LINE_LATEST}, ultima din linia ${CUR_LINE}?"; then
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
        bad ".env nu are cheia CORE_VERSION: nu pot schimba versiunea ECC."
        return 1
    fi
    cp -p .env "$UPD_DIR/env-before-tag"
    sed -E "s#^(CORE_VERSION=[\"']?[^\"'[:space:]]*:)[^\"'[:space:]]+#\1${new}#" .env >"$TMPD/env.new"
    cat "$TMPD/env.new" >.env
    if ! ecc_roles_reset || { parse_ref "$CORE_IMAGE" && [ "$REG_TAG" != "$new" ]; }; then
        cat "$UPD_DIR/env-before-tag" >.env
        ecc_roles_reset || true
        bad "Nu am putut scrie ${new} în CORE_VERSION; .env a rămas cum era."
        return 1
    fi
    upd_set TAG_FROM "$CUR_TAG"
    upd_set TAG_TO "$new"
    ok "CORE_VERSION=${CORE_REPO}:${new} în .env (era ${CUR_TAG}); fișierul de dinainte: ${UPD_DIR}/env-before-tag"
    return 0
}

check_docker_space() {
    local d free
    d=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null) || return 0
    free=$(df -Pk "$d" 2>/dev/null | awk 'NR==2{print $4}') || return 0
    [ -n "$free" ] || return 0
    if [ "$free" -lt "$MIN_DOCKER_FREE_KB" ]; then
        warn "Pe ${d} sunt libere doar $(human_kb "$free"); imaginile noi pot avea câteva sute de MB."
        ask_no "Continui totuși?" || return 1
    fi
    return 0
}

show_state_brief() {
    printf '\n'
    info "Containerele acum:"
    docker compose ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' 2>/dev/null | sed 's/^/      /' || true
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
            bad "Lipsește imaginea de dinainte pentru ${s}: ${tag}"
            missing=1
        fi
    done <"$dir/images.tsv"
    [ "$missing" = 0 ] || return 1
    if [ "$with_data" = 1 ]; then
        for vol in app db; do
            f="${vol}-${bts}.tar.gz"
            if [ ! -f "$bdir/$bts/$f" ]; then
                bad "Lipsește arhiva ${bdir}/${bts}/${f}"
                return 1
            fi
            if ! archive_ok "$bdir/$bts" "$f"; then
                bad "Arhiva ${bdir}/${bts}/${f} este coruptă."
                return 1
            fi
        done
        ok "Arhivele backup-ului ${bts} sunt întregi."
    fi

    if ecc_any_running; then
        maint_on || true
        maint_wait_quiet 60 || true
    fi
    info "Opresc ECC..."
    if ! stack_stop; then
        bad "Unele containere nu s-au oprit."
        return 1
    fi

    for f in docker-compose.yml .env; do
        if [ -f "$dir/config/$f" ] && ! cmp -s "$dir/config/$f" "$f"; then
            cp -p "$dir/config/$f" "$f"
            info "${f}: pus înapoi cum era înainte de actualizare."
        fi
    done
    if [ -d "$dir/config/docker" ] && ! diff -r -q "$dir/config/docker" docker >/dev/null 2>&1; then
        rm -rf docker
        cp -a "$dir/config/docker" docker
        info "docker/: pus înapoi cum era înainte de actualizare."
    fi
    if ! ecc_roles_reset; then
        bad "docker-compose.yml de dinainte nu poate fi citit."
        return 1
    fi

    while IFS=$'\t' read -r s ref id ver tag; do
        [ -n "$ref" ] && [ -n "$tag" ] || continue
        if ! docker tag "$tag" "$ref" >/dev/null 2>&1; then
            bad "Nu pot pune înapoi imaginea ${ref}."
            return 1
        fi
    done <"$dir/images.tsv"
    ok "Imaginile de dinainte sunt puse înapoi."

    if [ "$with_data" = 1 ]; then
        for vol in app db; do
            info "Restaurez volumul ${PROJECT}_${vol} din ${bdir}/${bts}/..."
            if ! volume_restore "$vol" "$bdir/$bts" "${vol}-${bts}.tar.gz"; then
                bad "Restaurarea volumului ${vol} a eșuat."
                return 1
            fi
        done
        ok "Datele din backup-ul ${bts} sunt restaurate."
    fi

    info "Pornesc versiunea de dinainte (în mentenanță)..."
    stack_start_in_maintenance up || return 1
    if [ "$(upd_get "$dir" WAS_MAINT)" = on ]; then
        info "ECC era în mentenanță înainte de actualizare; rămâne în mentenanță."
    else
        maint_finish || return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------------------------
# apply

# Nothing of the ECC changed: the update stopped before the stack was stopped, or backup.sh
# started the old stack again after its own failure.
abort_update() {
    local why=$1
    HANDLING=1
    PHASE=aborted
    if [ -n "$UPD_DIR" ] && [ -f "$UPD_DIR/images.tsv" ]; then
        # The version chosen in .env goes back too: nothing of it reached the ECC.
        if [ -f "$UPD_DIR/env-before-tag" ] && ! cmp -s "$UPD_DIR/env-before-tag" .env; then
            cat "$UPD_DIR/env-before-tag" >.env && info ".env pus înapoi cum era (CORE_VERSION)."
        fi
        repoint_running "$UPD_DIR"
        drop_rollback_tags "$TS"
        upd_set STATUS aborted
        upd_set ABORTED "$why"
    fi
    ecc_log "update ${TS}: oprită (${why}); ECC neschimbat"
    warn "Actualizarea s-a oprit (${why}). ECC rulează ca înainte${OLD_VERSION:+, versiunea ${OLD_VERSION}}."
}

# After the stack was stopped for the update. Keeps the ECC in maintenance, says what failed and
# offers the rollback. Ends the script with 1.
fail_update() {
    local what=$1 choice=no
    HANDLING=1
    PHASE=failed
    printf '\n'
    bad "Actualizarea a eșuat la: ${what}."
    upd_set STATUS failed
    upd_set FAILED_AT "$what"
    ecc_log "update ${TS}: EȘUAT la ${what} (ECC ${OLD_VERSION:-?} → ${NEW_VERSION:-?})"
    if ctr_running "$KV_SVC"; then maint_on >/dev/null 2>&1 || true; fi
    show_state_brief
    info "Diagnostic complet: sudo ./bin/diag.sh"
    printf '\n'
    if [ -n "$BACKUP_TS" ] && [ -z "$MAINT_ENDED_AT" ]; then
        info "ECC nu a primit nicio cerere de la backup (a stat în mentenanță): revenirea nu pierde nimic."
        if ask_yes "Revin la versiunea de dinainte (ECC ${OLD_VERSION:-?}: imaginile, configurația și datele din backup-ul ${BACKUP_TS})?"; then choice=data; fi
    elif [ -n "$BACKUP_TS" ]; then
        warn "ECC a ieșit din mentenanță la ${MAINT_ENDED_AT} și a putut primi cereri; restaurarea backup-ului ${BACKUP_TS} le pierde."
        if ask_no "Revin la versiunea de dinainte (ECC ${OLD_VERSION:-?}), cu datele din backup-ul ${BACKUP_TS}?"; then choice=data; fi
    else
        warn "Fără backup, revenirea pune înapoi imaginile și configurația, nu și datele."
        if ask_yes "Revin la imaginile de dinainte (ECC ${OLD_VERSION:-?})?"; then choice=images; fi
    fi
    if [ "$choice" = no ]; then
        warn "ECC rămâne în mentenanță, cu versiunea nouă pornită pe jumătate sau oprită."
        info "Mai târziu: sudo ./bin/update.sh rollback ${TS}   sau, după remediere: sudo ./bin/update.sh maintenance off"
        exit 1
    fi
    step "Rollback"
    trap '' INT
    local wd=0
    [ "$choice" = data ] && wd=1
    if do_rollback "$UPD_DIR" "$wd"; then
        upd_set STATUS rolled-back
        ecc_log "update ${TS}: rollback OK, ECC ${OLD_VERSION:-?}"
        ok "ECC rulează din nou versiunea de dinainte (${OLD_VERSION:-?})."
        info "Pachetul (scripturile) rămâne la versiunea nouă; configurația ECC este cea de dinainte."
        info "Pentru suport (support@fiscalpartner.md): ieșirea de mai sus și ${ECC_HISTORY}"
    else
        upd_set STATUS rollback-failed
        ecc_log "update ${TS}: rollback EȘUAT"
        bad "Rollback-ul nu a reușit; ECC rămâne oprit sau în mentenanță."
        info "Diagnostic: sudo ./bin/diag.sh   Ajutor: support@fiscalpartner.md"
    fi
    exit 1
}

apply_exit() {
    local rc=$?
    if [ "$HANDLING" = 0 ]; then
        case "$PHASE" in
            prepare | backup) abort_update "întreruptă (cod ${rc})" ;;
            stopping)
                HANDLING=1
                warn "Întreruptă în timpul opririi; pornesc ECC din nou, neschimbat..."
                stack_start_in_maintenance start && maint_finish || true
                abort_update "întreruptă în timpul opririi (cod ${rc})"
                ;;
            stopped | starting | checked | finishing) fail_update "o eroare neașteptată (cod ${rc})" ;;
        esac
    fi
    tmp_clean
}

cmd_apply() {
    local resumed=0 pkg_rc=0 pkg_line="" before s t0 tdown=0 keep=0 do_backup=1
    load_stack
    ecc_lock
    tmp_init
    trap apply_exit EXIT
    trap 'exit 130' INT TERM

    if [ -n "${ECC_UPDATE_TS:-}" ] && [ -d "$UPDATES_DIR/$ECC_UPDATE_TS" ]; then
        TS=$ECC_UPDATE_TS
        resumed=1
    else
        TS=$(date +%Y%m%d-%H%M%S)
        while [ -e "$UPDATES_DIR/$TS" ]; do
            sleep 1
            TS=$(date +%Y%m%d-%H%M%S)
        done
    fi
    unset ECC_UPDATE_TS
    UPD_DIR="$UPDATES_DIR/$TS"

    printf '\n%sECC: actualizare%s  (%s, %s)\n' "$C_BLD" "$C_RST" "$(hostname 2>/dev/null || echo '?')" "$(date '+%Y-%m-%d %H:%M')"
    if [ "$(ctr_state "$PREPARE_SVC")" = running ]; then
        die "core-prepare rulează: o migrare a bazei de date este în curs. Așteptați să se termine (sudo ./bin/diag.sh watch), apoi rulați din nou." 1
    fi

    PHASE=prepare
    if [ "$resumed" = 0 ]; then
        step "1. Starea de acum, pentru rollback"
        snapshot_state
        ok "Salvată în ${UPD_DIR}/ (ECC ${OLD_VERSION:-?}; imaginile care rulează sunt păstrate ca ecc-rollback/${PROJECT})."
    else
        OLD_VERSION=$(upd_get "$UPD_DIR" OLD_VERSION)
        info "Continui actualizarea ${TS} cu versiunea nouă a scriptului."
    fi

    if [ "$SKIP_GIT" = 0 ]; then
        step "2. Pachetul (GitHub)"
        pkg_line=$("$ROOT/bin/git-update.sh" --short 2>&1) || pkg_rc=$?
        pkg_line=$(printf '%s\n' "$pkg_line" | tail -n 1)
        case "$pkg_rc" in
            0) ok "$pkg_line" ;;
            3) info "$pkg_line" ;;
            10)
                warn "$pkg_line"
                before=$(git_head)
                if "$ROOT/bin/git-update.sh"; then
                    if [ "$(git_head)" != "$before" ]; then
                        upd_set GIT_NEW "$(git_head)"
                        info "Continui cu versiunea nouă a acestui script..."
                        tmp_clean
                        trap - EXIT INT TERM
                        export ECC_UPDATE_TS="$TS"
                        exec "$SELF" apply --skip-git "${CMD_ARGS[@]}"
                    fi
                elif ! ask_yes "Pachetul nu a fost actualizat (vedeți mai sus). Continui cu imaginile ECC?"; then
                    abort_update "pachetul nu a putut fi actualizat"
                    exit 1
                fi
                ;;
            *)
                warn "$pkg_line"
                if ! ask_yes "Pachetul nu poate fi verificat. Continui cu imaginile ECC?"; then
                    abort_update "pachetul nu a putut fi verificat"
                    exit 1
                fi
                ;;
        esac
    fi

    step "3. Versiunea ECC"
    if ! choose_target; then
        abort_update "versiunea cerută nu poate fi folosită"
        exit 1
    fi
    if [ -n "$TARGET_TAG" ] && ! set_core_tag "$TARGET_TAG"; then
        abort_update "CORE_VERSION nu a putut fi schimbat"
        exit 1
    fi

    step "4. Imaginile noi (ECC rulează în continuare)"
    if ! check_docker_space; then
        abort_update "puțin spațiu pe disc"
        exit 1
    fi
    info "Descarc din ${REGISTRY_DOMAIN:-registry}..."
    if ! docker compose pull -q >"$TMPD/pull.log" 2>&1; then
        bad "Descărcarea imaginilor a eșuat:"
        tail -n 6 "$TMPD/pull.log" | sed 's/^/      /'
        abort_update "descărcarea imaginilor a eșuat"
        exit 1
    fi
    ok "Imaginile sunt descărcate."
    detect_changes
    if [ "${#CHANGED[@]}" -eq 0 ]; then
        ok "Nimic de aplicat: fiecare serviciu rulează deja imaginea și configurația de acum. ECC nu a fost oprit."
        [ -z "$NEXT_LINE" ] || [ -n "$TARGET_TAG" ] ||
            info "Linia nouă ${NEXT_LINE} rămâne disponibilă: sudo ./bin/update.sh apply --to v${NEXT_LINE}"
        drop_rollback_tags "$TS"
        rm -rf "${UPD_DIR:?}"
        PHASE="done"
        ecc_log "update: nimic de aplicat, ECC ${OLD_VERSION:-?}${NEXT_LINE:+ (linia nouă ${NEXT_LINE} neaplicată)}"
        exit 0
    fi
    NEW_VERSION=$(img_version "$CORE_IMAGE" || true)
    upd_set NEW_VERSION "$NEW_VERSION"

    step "5. Ce se schimbă"
    if [ -n "$NEW_VERSION" ] && [ "$NEW_VERSION" != "$OLD_VERSION" ]; then
        info "ECC ${OLD_VERSION:-?} → ${NEW_VERSION}${TARGET_TAG:+ (CORE_VERSION ${CUR_TAG} → ${TARGET_TAG})}"
    fi
    for s in "${CHANGED[@]}"; do info "${s}: ${REASON[$s]}"; done
    if ! ecc_any_running && ! ask_yes "ECC nu rulează acum. Îl actualizez și îl pornesc?"; then
        abort_update "ECC nu rula și nu l-am pornit"
        exit 0
    fi
    if [ "$NO_BACKUP" = 1 ]; then
        do_backup=0
        warn "Fără backup (--no-backup): la o eroare se poate reveni la imaginile vechi, nu și la datele de dinainte."
    elif ! ask_yes "Fac backup înainte (recomandat: la o eroare se revine fără pierderi)?"; then
        do_backup=0
    fi
    printf '\n'
    if [ "$do_backup" = 1 ]; then
        info "Urmează: backup în ${BACKUP_DIR}/${TS}/, pornirea versiunii noi în mentenanță (migrarea bazei de date, serviciile), verificări, ieșirea din mentenanță."
    else
        info "Urmează: oprirea, pornirea versiunii noi în mentenanță (migrarea bazei de date, serviciile), verificări, ieșirea din mentenanță."
    fi
    info "ECC nu primește cereri (răspunde 503) pe durata lor, de obicei câteva minute."
    if ! ask_yes "Pornesc actualizarea acum?"; then
        abort_update "oprită înainte de a începe"
        exit 0
    fi

    t0=$SECONDS
    if [ "$do_backup" = 1 ]; then
        step "6. Backup (ECC intră în mentenanță și se oprește)"
        PHASE=backup
        if ! ECC_BACKUP_TIMESTAMP="$TS" "$ROOT/bin/backup.sh" --leave-stopped -d "$BACKUP_DIR"; then
            bad "Backup-ul nu a reușit; actualizarea NU a început."
            abort_update "backup-ul a eșuat"
            exit 1
        fi
        BACKUP_TS=$TS
        upd_set BACKUP_TS "$TS"
        upd_set BACKUP_DIR "$(cd "$BACKUP_DIR" && pwd)"
    else
        step "6. Mentenanță și oprire (fără backup)"
        PHASE=stopping
        if ecc_any_running; then
            maint_on || warn "Nu am putut pune ECC în mentenanță; îl opresc direct."
            maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" || info "Continui: la oprire fiecare serviciu mai are 60 s să termine."
        fi
        if ! stack_stop; then
            bad "Unele containere nu s-au oprit."
            HANDLING=1
            stack_start_in_maintenance start && maint_finish || true
            abort_update "ECC nu s-a oprit"
            exit 1
        fi
        ok "ECC este oprit."
    fi
    PHASE=stopped
    upd_set STATUS applying

    step "7. Pornesc versiunea nouă (în mentenanță)"
    PHASE=starting
    stack_start_in_maintenance up || fail_update "pornirea versiunii noi"
    NEW_VERSION=$(running_version)
    upd_set NEW_VERSION "$NEW_VERSION"
    ok "ECC ${NEW_VERSION:-nou} rulează în mentenanță și a trecut verificările."

    step "8. Ieșirea din mentenanță"
    PHASE=checked
    if [ "$(upd_get "$UPD_DIR" WAS_MAINT)" = on ]; then
        info "ECC era în mentenanță înainte de actualizare; rămâne în mentenanță."
        keep=1
    elif [ "$KEEP_MAINT" = 1 ]; then
        info "ECC rămâne în mentenanță (--keep-maintenance)."
        keep=1
    elif ! ask_yes "Scot ECC din mentenanță acum?"; then
        keep=1
    fi
    if [ "$keep" = 1 ]; then
        upd_set MAINT_KEPT 1
    else
        PHASE=finishing
        tdown=$((SECONDS - t0))
        maint_finish || fail_update "verificările de după ieșirea din mentenanță"
        upd_set MAINT_ENDED_AT "$MAINT_ENDED_AT"
    fi

    PHASE="done"
    upd_set STATUS ok
    upd_set FINISHED "$(date '+%Y-%m-%d %H:%M:%S %z')"
    ecc_log "update ${TS}: OK, ECC ${OLD_VERSION:-?} → ${NEW_VERSION:-?}${BACKUP_TS:+, backup ${BACKUP_TS}}, $(fmt_dur $((SECONDS - t0)))"
    prune_rollbacks

    step "Gata"
    ok "ECC ${OLD_VERSION:-?} → ${NEW_VERSION:-?}."
    if [ "$keep" = 1 ]; then
        warn "ECC este încă în mentenanță. După verificare: sudo ./bin/update.sh maintenance off"
    else
        info "ECC nu a primit cereri $(fmt_dur "$tdown")."
    fi
    [ -z "$BACKUP_TS" ] || info "Backup: ${BACKUP_DIR}/${BACKUP_TS}/"
    info "Dacă observați o problemă: sudo ./bin/update.sh rollback   (revine la ${OLD_VERSION:-versiunea de dinainte})"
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
    [ "${#POS[@]}" -le 1 ] || die "rollback primește cel mult o dată-oră." 64
    load_stack
    ecc_lock
    tmp_init
    trap tmp_clean EXIT
    if [ -z "$ts" ]; then
        while read -r d; do
            case "$(upd_get "$UPDATES_DIR/$d" STATUS)" in
                ok | failed | rollback-failed)
                    ts=$d
                    break
                    ;;
            esac
        done < <(ls -1 "$UPDATES_DIR" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r || true)
        [ -n "$ts" ] || die "nu găsesc nicio actualizare de anulat (vedeți: ./bin/update.sh history)." 1
    fi
    dir="$UPDATES_DIR/$ts"
    [ -f "$dir/info.env" ] || die "nu găsesc actualizarea ${ts} în ${UPDATES_DIR}/ (vedeți: ./bin/update.sh history)." 1
    UPD_DIR=$dir
    TS=$ts
    st=$(upd_get "$dir" STATUS)
    old=$(upd_get "$dir" OLD_VERSION)
    new=$(upd_get "$dir" NEW_VERSION)
    bts=$(upd_get "$dir" BACKUP_TS)
    bdir=$(upd_get "$dir" BACKUP_DIR)
    case "$st" in
        rolled-back) die "actualizarea ${ts} a fost deja anulată." 1 ;;
        aborted | started) die "actualizarea ${ts} nu a schimbat ECC (stare: ${st})." 1 ;;
    esac

    step "Rollback la starea de dinainte de actualizarea $(ts_human "$ts")"
    info "Atunci: ECC ${old:-?} → ${new:-?}, stare: ${st}. Acum rulează: $(running_version)"
    if [ -n "$bts" ] && [ -f "$bdir/$bts/db-${bts}.tar.gz" ]; then
        if [ "$st" != ok ] && [ -z "$(upd_get "$dir" MAINT_ENDED_AT)" ] && [ "$(maint_state)" != off ] &&
            ! maint_ended_since "$bts"; then
            info "ECC nu a ieșit din mentenanță după backup-ul ${bts}: restaurarea datelor nu pierde nimic."
            if ask_yes "Restaurez și datele din backup-ul ${bts}?"; then wd=1; fi
        else
            warn "Restaurarea datelor din backup-ul ${bts} PIERDE tot ce s-a înregistrat în ECC după $(ts_human "$bts")."
            if ask_no "Restaurez și datele din backup-ul ${bts}?"; then wd=1; fi
        fi
    else
        warn "Backup-ul acestei actualizări nu există: revin doar la imagini și la configurație."
    fi
    [ "$wd" = 1 ] || warn "Fără date, versiunea veche pornește pe baza de date lăsată de cea nouă; dacă nu pornește, restaurați un backup (./bin/restore.sh)."
    if ! ask_yes "Revin acum la ECC ${old:-de dinainte}? ECC nu primește cereri câteva minute."; then
        info "Nu am schimbat nimic."
        return 0
    fi
    if [ "$wd" = 1 ] && ask_yes "Fac întâi un backup al stării de acum?"; then
        safety=$(date +%Y%m%d-%H%M%S)
        while [ -e "${BACKUP_DIR}/${safety}" ]; do
            sleep 1
            safety=$(date +%Y%m%d-%H%M%S)
        done
        if ! ECC_BACKUP_TIMESTAMP="$safety" "$ROOT/bin/backup.sh" --leave-stopped -d "$BACKUP_DIR"; then
            safety=""
            ask_no "Backup-ul nu a reușit. Continui rollback-ul fără el?" || die "rollback oprit; ECC rulează ca înainte." 1
        fi
    fi
    trap '' INT
    if do_rollback "$dir" "$wd"; then
        upd_set STATUS rolled-back
        if [ "$wd" = 1 ]; then d=", date din backup-ul ${bts}"; else d=", fără date"; fi
        ecc_log "rollback ${ts}: OK, ECC ${new:-?} → ${old:-?}${d}${safety:+, starea de dinainte: backup ${safety}}"
        ok "ECC rulează versiunea de dinainte de actualizarea ${ts} (${old:-?})."
        [ -z "$safety" ] || info "Starea de dinainte de rollback: backup ${BACKUP_DIR}/${safety}/"
        return 0
    fi
    upd_set STATUS rollback-failed
    ecc_log "rollback ${ts}: EȘUAT"
    bad "Rollback-ul nu a reușit; ECC rămâne oprit sau în mentenanță."
    [ -z "$safety" ] || info "Starea de dinainte de rollback: backup ${BACKUP_DIR}/${safety}/ (./bin/restore.sh)"
    info "Diagnostic: sudo ./bin/diag.sh   Ajutor: support@fiscalpartner.md"
    return 1
}

# ---------------------------------------------------------------------------------------------
# maintenance, history

maint_status() {
    local m holders
    m=$(maint_state)
    case "$m" in
        on) warn "ECC este în mentenanță: cererile primesc 503." ;;
        off) ok "ECC nu este în mentenanță." ;;
        *) info "Starea mentenanței nu poate fi citită: Redis (${KV_SVC}) nu rulează sau nu răspunde." ;;
    esac
    if ctr_running "$HTTP_SVC"; then
        info "API: /api/health $(http_health); API-ul de casă (/api/sp/v1/status) $(http_pos_status), 503 înseamnă mentenanță."
    else
        info "API-ul (${HTTP_SVC}) nu rulează."
    fi
    holders=$(leader_holders | tr '\n' ' ')
    holders=${holders% }
    if [ -n "$holders" ]; then
        info "Servicii de fundal în lucru: ${holders}"
    else
        info "Niciun serviciu de fundal nu lucrează."
    fi
    [ "$(ctr_state "$PREPARE_SVC")" != running ] || warn "core-prepare rulează: migrarea bazei de date este în curs."
}

cmd_maintenance() {
    local sub=${POS[0]:-status}
    [ "${#POS[@]}" -le 1 ] || die "maintenance on|off|status" 64
    load_stack
    case "$sub" in
        status)
            step "Mentenanța ECC"
            maint_status
            ;;
        on)
            ecc_lock
            step "ECC intră în mentenanță"
            maint_on || exit 1
            maint_wait_quiet "${ECC_QUIET_TIMEOUT:-180}" || true
            ecc_log "maintenance on"
            info "Ieșire din mentenanță: sudo ./bin/update.sh maintenance off"
            ;;
        off)
            ecc_lock
            step "ECC iese din mentenanță"
            if [ "$(maint_state)" = off ]; then
                ok "ECC nu este în mentenanță."
                return 0
            fi
            if ! maint_finish; then
                ecc_log "maintenance off: verificările au EȘUAT"
                exit 1
            fi
            ecc_log "maintenance off"
            ;;
        *) die "maintenance on|off|status" 64 ;;
    esac
}

cmd_history() {
    local n=${POS[0]:-20}
    [[ "$n" =~ ^[0-9]+$ ]] || die "history N: N este un număr." 64
    if [ ! -f "$ECC_HISTORY" ]; then
        info "Nicio operație înregistrată încă (${ECC_HISTORY})."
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
            [ "${#POS[@]}" -eq 0 ] || die "check nu primește argumente: ${POS[*]}" 64
            trap tmp_clean EXIT
            cmd_check || rc=$?
            exit "$rc"
            ;;
        apply)
            [ "${#POS[@]}" -eq 0 ] || die "apply nu primește argumente: ${POS[*]}" 64
            cmd_apply
            ;;
        rollback) cmd_rollback ;;
        maintenance) cmd_maintenance ;;
        history) cmd_history ;;
    esac
}

main
