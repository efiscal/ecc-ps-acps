#!/bin/bash
#
# Brings this package (the scripts in bin/, docker-compose.yml, .env, docker/) up to date with
# GitHub, on the branch it is on (v1.2, main...), keeping what was changed locally:
#
#     ./bin/git-update.sh            shows what is new on GitHub, asks, then updates
#     ./bin/git-update.sh --check    only shows (changes nothing but git's view of GitHub)
#     ./bin/git-update.sh --yes      updates without questions (a conflict still stops it)
#
# It never stops or restarts the ECC. A change to docker-compose.yml, .env or docker/ takes effect
# at the next start; `sudo ./bin/update.sh apply` applies it with a backup, maintenance and checks.
#
# Local changes:
#   - in a file GitHub did not change: kept as they are;
#   - in .env and docker/env/*.env: merged key by key (your value stays for a key you changed and
#     GitHub did not; GitHub's value comes for a key GitHub changed and you did not; a key changed
#     on both sides is a question);
#   - in another file GitHub changed too: merged line by line (git merge-file); if both changed the
#     same lines, a question: GitHub's version, yours, or stop.
# Before it changes anything it saves the state in .ecc-update/git/<date>/ (the commit, a patch of
# the local changes, the files it merged), and a failure puts everything back as it was.
#
# Works with sudo too: git then runs as the user who owns the folder, so the files stay theirs.
# It does not use _common.sh: it has to work when .env, jq or docker-compose.yml are broken.

set -euo pipefail

usage() {
    cat <<EOF
Utilizare: ./bin/git-update.sh [--check] [--yes]

Aduce de pe GitHub ultima versiune a acestui pachet (scripturile din bin/, docker-compose.yml,
.env, docker/), pe ramura pe care sunteți, și păstrează modificările făcute local.
Nu oprește și nu repornește ECC.

  ./bin/git-update.sh            arată ce e nou pe GitHub, întreabă, apoi actualizează
  ./bin/git-update.sh --check    doar arată ce e nou (nu modifică fișierele)
  ./bin/git-update.sh --yes      actualizează fără întrebări (un conflict tot o oprește)

Modificările la docker-compose.yml, .env sau docker/ ajung în ECC la următoarea pornire.
Aplicați-le în siguranță (backup, mentenanță, verificări, rollback) cu:
  sudo ./bin/update.sh apply

Coduri de ieșire: 0 la zi sau actualizat, 10 există o actualizare (--check), 2 nu se poate
actualiza (rețea, conflict, commit-uri locale), 3 nu este un clone git, 64 argumente greșite.
EOF
}

MODE=apply
SHORT=0
for a in "$@"; do
    case "$a" in
        --check) MODE=check ;;
        --short)
            MODE=check
            SHORT=1
            ;;
        -y | --yes) export ECC_ASSUME_YES=1 ;;
        -h | --help | help)
            usage
            exit 0
            ;;
        *)
            printf 'EROARE: argument necunoscut: %s\n\n' "$a" >&2
            usage >&2
            exit 64
            ;;
    esac
done

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
cd "$ROOT"
# shellcheck source=_ecc.sh
source "$ROOT/bin/_ecc.sh"

OLD_REPO="efiscal/servicii-si-produse"
NEW_REPO="efiscal/ecc-ps-acps"
STACK_FILES_RE='^(docker-compose\.yml|\.env|docker/)'

# --short: one line for update.sh, nothing else.
say() { [ "$SHORT" = 1 ] || printf '%s\n' "$*"; }
short() {
    [ "$SHORT" = 1 ] && printf '%s\n' "$*"
    return 0
}
fail() {
    if [ "$SHORT" = 1 ]; then printf '%s\n' "$1"; else bad "$1"; fi
    exit "${2:-2}"
}

# git as the folder's owner when run by root, so nothing in .git becomes root's.
GIT=(git)
setup_git() {
    command -v git >/dev/null 2>&1 || fail "git nu este instalat pe acest server." 3
    [ -e "$ROOT/.git" ] || fail "${ROOT} nu este un clone git: actualizarea se face doar pentru un pachet clonat cu git clone." 3
    local owner me
    owner=$(stat -c %U "$ROOT/.git")
    me=$(id -un)
    if [ "$(id -u)" = 0 ] && [ "$owner" != root ] && [ "$owner" != UNKNOWN ]; then
        command -v runuser >/dev/null 2>&1 || fail "lipsește runuser; rulați fără sudo, ca ${owner}." 2
        GIT=(runuser -u "$owner" -- git)
    elif [ "$(id -u)" != 0 ] && [ "$owner" != "$me" ]; then
        fail "folderul aparține lui ${owner}: rulați ca ${owner} sau cu sudo." 2
    fi
    if [ ! -t 0 ]; then export GIT_TERMINAL_PROMPT=0; fi
}
g() { "${GIT[@]}" -C "$ROOT" "$@"; }

# n_of N ONE MANY: "o modificare nouă" for 1, "3 modificări noi" for more (MANY may hold %s for N).
n_of() {
    if [ "$1" = 1 ]; then printf '%s' "$2"; elif [[ "$3" == *%s* ]]; then printf "$3" "$1"; else printf '%s %s' "$1" "$3"; fi
}

# Lines (vX.Y) on GitHub newer than the branch we are on, if it is one.
newer_lines() {
    local cur=$1 heads
    [[ "$cur" =~ ^v([0-9]+)\.([0-9]+)$ ]] || return 0
    heads=$(timeout 60 "${GIT[@]}" -C "$ROOT" ls-remote --heads origin 2>/dev/null | sed -n 's#.*refs/heads/\(v[0-9]*\.[0-9]*\)$#\1#p') || return 0
    printf '%s\n' "$heads" | sort -V | awk -v c="$cur" '
        function key(v,  a) { sub(/^v/, "", v); split(v, a, "."); return a[1] * 100000 + a[2] }
        key($0) > key(c) { print }'
}

# ---------------------------------------------------------------------------------------------
# Merging one file that both sides changed

# KEY=VALUE files: prints KEY<TAB>VALUE, the last value of each key, \r removed.
env_pairs() { sed -e 's/\r$//' "$1" | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=\(.*\)$/\1\t\2/p'; }

# merge_env BASE LOCAL REMOTE OUT: GitHub's file (its order and comments) with your values for the
# keys only you changed, and the keys only you added at the end. A key both sides changed to
# different values is asked about (interactive) or stops the update (--yes, no terminal).
merge_env() {
    local base=$1 loc=$2 rem=$3 out=$4 k v line choice
    local -A B=() L=() R=() PICK=()
    while IFS=$'\t' read -r k v; do B[$k]=$v; done < <(env_pairs "$base")
    while IFS=$'\t' read -r k v; do L[$k]=$v; done < <(env_pairs "$loc")
    while IFS=$'\t' read -r k v; do R[$k]=$v; done < <(env_pairs "$rem")

    # Keys changed by you: value differs from the base, added, or deleted.
    local -a mine=()
    for k in "${!L[@]}"; do
        if [ -z "${B[$k]+x}" ] || [ "${L[$k]}" != "${B[$k]}" ]; then mine+=("$k"); fi
    done
    for k in "${!B[@]}"; do [ -n "${L[$k]+x}" ] || mine+=("$k"); done

    # A key missing from a file compares as NONE (a newline: no value read by env_pairs has one),
    # so "missing in the base" and "missing on GitHub" are the same state, not a change.
    local NONE=$'\n'
    for k in "${mine[@]}"; do
        local lv="${L[$k]-$NONE}" rv="${R[$k]-$NONE}" bv="${B[$k]-$NONE}"
        if [ "$rv" = "$bv" ] || [ "$rv" = "$lv" ]; then
            PICK[$k]=local
            continue
        fi
        # Both sides changed it, differently.
        [ "$lv" != "$NONE" ] || lv="<șters>"
        [ "$rv" != "$NONE" ] || rv="<șters>"
        [ "$bv" != "$NONE" ] || bv="<nu exista>"
        if [ "${ECC_ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then
            bad "${REL}: ${k} a fost schimbat și la dvs. și pe GitHub (dvs.: ${lv}; GitHub: ${rv})."
            return 1
        fi
        printf '\n  %s: cheia %s a fost schimbată pe ambele părți:\n' "$REL" "$k"
        printf '      înainte:    %s\n      la dvs.:    %s\n      pe GitHub:  %s\n' "$bv" "$lv" "$rv"
        while true; do
            read -r -p "  Păstrați valoarea dvs. (l), luați valoarea de pe GitHub (g) sau opriți actualizarea (a)? [l/g/a] " choice || choice=a
            case "$choice" in
                l | L) PICK[$k]=local && break ;;
                g | G) PICK[$k]=remote && break ;;
                a | A) return 1 ;;
            esac
        done
    done

    : >"$out"
    local -A seen=()
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]]; then
            k=${BASH_REMATCH[1]}
            seen[$k]=1
            if [ "${PICK[$k]:-remote}" = local ]; then
                [ -n "${L[$k]+x}" ] && printf '%s=%s\n' "$k" "${L[$k]}" >>"$out"
                continue # deleted by you: left out
            fi
        fi
        printf '%s\n' "$line" >>"$out"
    done <"$rem"
    # Keys you added (or kept) that GitHub's file does not have.
    for k in "${mine[@]}"; do
        [ -n "${seen[$k]:-}" ] && continue
        [ "${PICK[$k]:-}" = local ] && [ -n "${L[$k]+x}" ] && printf '%s=%s\n' "$k" "${L[$k]}" >>"$out"
    done
    return 0
}

# merge_text BASE LOCAL REMOTE OUT: git merge-file; on conflicting lines, a question.
# merge-file only reads three files and writes stdout, so it runs as the current user: as the
# folder's owner (runuser) it could not read root's temporary files.
merge_text() {
    local base=$1 loc=$2 rem=$3 out=$4 n choice
    n=0
    git merge-file -p "$loc" "$base" "$rem" >"$out" 2>/dev/null || n=$?
    [ "$n" = 0 ] && return 0
    if [ "${ECC_ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then
        bad "${REL}: aceleași linii au fost schimbate și la dvs. și pe GitHub."
        return 1
    fi
    printf '\n  %s: aceleași linii au fost schimbate și la dvs. și pe GitHub.\n' "$REL"
    while true; do
        read -r -p "  Luați versiunea de pe GitHub (g, a dvs. se păstrează în ${SNAP}/local/), o păstrați pe a dvs. (l) sau opriți (a)? [g/l/a] " choice || choice=a
        case "$choice" in
            g | G)
                cp "$rem" "$out"
                return 0
                ;;
            l | L)
                cp "$loc" "$out"
                return 0
                ;;
            a | A) return 1 ;;
        esac
    done
}

# ---------------------------------------------------------------------------------------------

main() {
    setup_git

    local branch upstream url new_url="" old new behind ahead
    branch=$(g symbolic-ref --short -q HEAD) ||
        fail "nu sunteți pe o ramură (HEAD detașat). Treceți pe ramura pachetului, de exemplu: git checkout v1.2" 2
    if [ -e "$(g rev-parse --git-path MERGE_HEAD)" ] || [ -d "$(g rev-parse --git-path rebase-merge)" ] ||
        [ -d "$(g rev-parse --git-path rebase-apply)" ]; then
        fail "în acest folder a rămas un git merge sau rebase neterminat; terminați-l sau anulați-l întâi." 2
    fi
    url=$(g remote get-url origin 2>/dev/null) || fail "clone-ul nu are remote-ul origin." 2
    if [[ "$url" == *"$OLD_REPO"* ]]; then new_url=${url/$OLD_REPO/$NEW_REPO}; fi

    say ""
    say "${C_BLD}Pachetul ECC: ${ROOT}${C_RST}"
    say "  Ramura: ${branch}   GitHub: ${url}"
    [ -z "$new_url" ] || say "  Repository-ul a fost redenumit în ${NEW_REPO}; adresa se schimbă la actualizare."

    if ! timeout 120 "${GIT[@]}" -C "$ROOT" fetch --prune --quiet origin 2>/dev/null; then
        fail "nu pot citi GitHub (rețea, proxy sau acces). Verificați: git -C '${ROOT}' fetch origin" 2
    fi
    upstream=$(g rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || upstream="origin/${branch}"
    g rev-parse -q --verify "${upstream}^{commit}" >/dev/null ||
        fail "pe GitHub nu există ramura ${branch}." 2

    old=$(g rev-parse HEAD)
    new=$(g rev-parse "$upstream")
    behind=$(g rev-list --count "HEAD..${upstream}")
    ahead=$(g rev-list --count "${upstream}..HEAD")

    local lines
    lines=$(newer_lines "$branch" | tr '\n' ' ')
    lines=${lines% }

    if [ "$behind" = 0 ]; then
        if [ "$ahead" != 0 ]; then
            say "  Aveți $(n_of "$ahead" "un commit local" "commit-uri locale") care nu sunt pe GitHub; de pe GitHub nu e nimic nou."
        fi
        ok_line="pachetul este la zi (${branch} @ $(g rev-parse --short HEAD), $(g log -1 --format=%cs HEAD))${lines:+; pe GitHub există și linia nouă ${lines}}"
        if [ "$SHORT" = 1 ]; then short "$ok_line"; else ok "Pachetul este la zi: ${branch} @ $(g log -1 --format='%h, %cs: %s' HEAD)"; fi
        [ -z "$lines" ] || say "  Pe GitHub există și linia nouă: ${lines}. Treceți la ea doar împreună cu Fiscal Partner."
        if [ "$MODE" = apply ] && [ -n "$new_url" ]; then
            g remote set-url origin "$new_url" && info "Adresa GitHub actualizată: ${new_url}"
        fi
        return 0
    fi

    if [ "$ahead" != 0 ]; then
        fail "ramura ${branch} are $(n_of "$ahead" "un commit local" "commit-uri locale") și $(n_of "$behind" "o modificare nouă" "modificări noi") pe GitHub (s-au despărțit). Nu o actualizez automat; cereți ajutor la support@fiscalpartner.md." 2
    fi

    if [ "$SHORT" = 1 ]; then
        short "$(n_of "$behind" "o modificare nouă" "modificări noi") pe GitHub (${branch}: $(g rev-parse --short HEAD) → $(g rev-parse --short "$upstream"))${lines:+; există și linia nouă ${lines}}"
        exit 10
    fi

    warn "Pe GitHub $(n_of "$behind" "este o modificare nouă" "sunt %s modificări noi") pe ${branch}:"
    g log --format='      %h  %cs  %s' -n 20 "HEAD..${upstream}"
    [ "$behind" -le 20 ] || say "      ... și încă $((behind - 20))"

    local -a incoming=() modified=() overlap=() added_untracked=()
    local f
    mapfile -t incoming < <(g diff --name-only HEAD "$upstream")
    mapfile -t modified < <(g diff --name-only HEAD)
    say ""
    say "  Fișiere care se schimbă:"
    for f in "${incoming[@]}"; do
        if [[ "$f" =~ $STACK_FILES_RE ]]; then say "      ${f}   (configurația ECC)"; else say "      ${f}"; fi
    done
    for f in "${incoming[@]}"; do
        if grep -qxF -- "$f" < <(printf '%s\n' "${modified[@]}"); then
            # Deleted here and changed on GitHub: no merge makes sense; the person decides.
            if [ ! -e "$f" ]; then
                local gone="${f}: l-ați șters local, iar pe GitHub s-a schimbat. Readuceți-l cu: git checkout -- ${f}"
                if [ "$MODE" = check ]; then
                    warn "$gone"
                    continue
                fi
                fail "${gone}   apoi rulați din nou. Nu am schimbat nimic." 2
            fi
            overlap+=("$f")
        elif [ -e "$f" ] && ! g cat-file -e "HEAD:$f" 2>/dev/null; then
            added_untracked+=("$f")
        fi
    done
    if [ "${#modified[@]}" -gt 0 ]; then
        say ""
        say "  Modificări locale (se păstrează): ${modified[*]}"
        [ "${#overlap[@]}" -eq 0 ] || say "  Schimbate și pe GitHub, se îmbină: ${overlap[*]}"
    fi
    [ "${#added_untracked[@]}" -eq 0 ] ||
        say "  Fișiere locale cu același nume ca unele noi de pe GitHub (se mută deoparte): ${added_untracked[*]}"
    [ -z "$lines" ] || say "  Pe GitHub există și linia nouă: ${lines}. Treceți la ea doar împreună cu Fiscal Partner."

    if [ "$MODE" = check ]; then
        say ""
        say "  Pentru actualizare: ./bin/git-update.sh"
        exit 10
    fi

    say ""
    ask_yes "Actualizez pachetul acum?" || {
        say "Nu am schimbat nimic."
        exit 0
    }

    ecc_lock
    TS=$(date +%Y%m%d-%H%M%S)
    SNAP="$ECC_STATE_DIR/git/$TS"
    ecc_state_dir
    mkdir -p "$SNAP/merged" "$SNAP/local" "$SNAP/untracked"
    ecc_own "$ECC_STATE_DIR/git" "$SNAP" "$SNAP/merged" "$SNAP/local" "$SNAP/untracked"
    printf '%s\n' "$old" >"$SNAP/head"
    g diff --binary HEAD >"$SNAP/local.patch"

    # Merge each file both sides changed, into $SNAP/merged/, before touching anything.
    local base rem m
    for f in "${overlap[@]}"; do
        REL=$f
        mkdir -p "$SNAP/merged/$(dirname "$f")" "$SNAP/local/$(dirname "$f")"
        cp -a "$f" "$SNAP/local/$f"
        base=$(mktemp)
        rem=$(mktemp)
        g show "HEAD:$f" >"$base" 2>/dev/null || : >"$base"
        if ! g show "${upstream}:$f" >"$rem" 2>/dev/null; then
            rm -f "$base" "$rem"
            fail "${f}: GitHub l-a șters, iar la dvs. este modificat. Copia dvs.: ${SNAP}/local/${f}. Nu am schimbat nimic." 2
        fi
        m="$SNAP/merged/$f"
        if [[ "$(basename "$f")" == *.env ]] || [ "$(basename "$f")" = .env ]; then
            merge_env "$base" "$f" "$rem" "$m" || {
                rm -f "$base" "$rem"
                fail "actualizare oprită; nu am schimbat nimic." 2
            }
        else
            merge_text "$base" "$f" "$rem" "$m" || {
                rm -f "$base" "$rem"
                fail "actualizare oprită; nu am schimbat nimic." 2
            }
        fi
        rm -f "$base" "$rem"
    done

    # From here on: any failure puts everything back as it was.
    restore_state() {
        bad "Actualizarea nu a reușit; pun totul înapoi cum era."
        g reset -q --hard "$old" || true
        if [ -s "$SNAP/local.patch" ]; then g apply --binary "$ROOT/$SNAP/local.patch" || true; fi
        for f in "${added_untracked[@]}"; do
            [ -e "$SNAP/untracked/$f" ] && mkdir -p "$(dirname "$f")" && mv "$SNAP/untracked/$f" "$f"
        done
        ecc_log "git-update: FAILED, put back at $(g rev-parse --short "$old")"
    }

    for f in "${added_untracked[@]}"; do
        mkdir -p "$SNAP/untracked/$(dirname "$f")"
        mv "$f" "$SNAP/untracked/$f"
    done
    if [ "${#overlap[@]}" -gt 0 ]; then
        g checkout -q -- "${overlap[@]}"
    fi
    if ! g merge -q --ff-only "$upstream" 2>"$SNAP/merge.err"; then
        sed 's/^/      /' "$SNAP/merge.err"
        restore_state
        exit 2
    fi
    for f in "${overlap[@]}"; do
        if ! cat "$SNAP/merged/$f" >"$f"; then
            restore_state
            exit 2
        fi
    done
    if [ -n "$new_url" ]; then
        g remote set-url origin "$new_url" && info "Adresa GitHub actualizată: ${new_url}"
    fi

    ok "Pachetul este actualizat: ${branch} $(g rev-parse --short "$old") → $(g rev-parse --short HEAD) ($(g log -1 --format=%cs HEAD))."
    [ "${#overlap[@]}" -eq 0 ] || ok "Modificările dvs. au fost îmbinate în: ${overlap[*]} (copiile de dinainte: ${SNAP}/local/)"
    [ "${#added_untracked[@]}" -eq 0 ] || warn "Fișierele dvs. cu același nume ca cele noi sunt în ${SNAP}/untracked/"
    ecc_log "git-update: ${branch} $(g rev-parse --short "$old") -> $(g rev-parse --short HEAD) ($(n_of "$behind" "o modificare" "modificări"))${overlap:+, îmbinate: ${overlap[*]}}"

    local stack_changed=0
    for f in "${incoming[@]}"; do [[ "$f" =~ $STACK_FILES_RE ]] && stack_changed=1; done
    if [ "$stack_changed" = 1 ]; then
        say ""
        warn "S-a schimbat configurația ECC (docker-compose.yml, .env sau docker/). Ea ajunge în ECC la"
        say "    următoarea pornire. Aplicați-o acum în siguranță (backup, mentenanță, verificări, rollback):"
        say "        sudo ./bin/update.sh apply"
    fi
    return 0
}

main "$@"
exit 0
