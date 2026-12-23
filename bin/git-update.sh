#!/bin/bash
#
# Brings this package (the scripts in bin/, docker-compose.yml, .env, docker/) up to date with
# GitHub, on the branch it is on (v1.2, main...), keeping what was changed locally:
#
#     ./bin/git-update.sh            shows what is new on GitHub, asks, then updates
#     ./bin/git-update.sh --check    only shows (changes nothing but git's view of GitHub)
#     ./bin/git-update.sh --yes      updates without questions (a conflict still stops it)
#     ./bin/git-update.sh --short    one line for update.sh (as --check)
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
# It does not use _common.sh: it has to work when .env, jq or docker-compose.yml are broken. Its
# messages come from _ui.sh (the chosen language, the local time on each line); .ecc-lang, the
# saved language, is in .gitignore, so an update keeps it.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
cd "$ROOT"
# shellcheck source=_ecc.sh
source "$ROOT/bin/_ecc.sh"

usage() {
    ui_help git-update <<'EOF'
Usage: ./bin/git-update.sh [--check] [--yes] [--lang xx]

Brings this package (the scripts in bin/, docker-compose.yml, .env, docker/) up to date
with GitHub, on the branch you are on, and keeps the changes made here.
It does not stop or restart ECC.

  ./bin/git-update.sh            shows what is new on GitHub, asks, then updates
  ./bin/git-update.sh --check    only shows what is new (changes no file)
  ./bin/git-update.sh --yes      updates without questions (a conflict still stops it)
  --lang xx                      language of the messages: en, ro, ru, uk (the saved one:
                                 ./bin/lang.sh)

Changes to docker-compose.yml, .env or docker/ reach ECC at the next start.
Apply them safely (backup, maintenance, checks, rollback) with:
  sudo ./bin/update.sh apply

Exit codes: 0 up to date or updated, 10 an update exists (--check), 2 cannot update
(network, conflict, local commits), 3 not a git clone, 64 wrong arguments.
EOF
}

MODE=apply
SHORT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --short)
            MODE=check
            SHORT=1
            ;;
        -y | --yes) export ECC_ASSUME_YES=1 ;;
        --lang)
            # its value was read by _ui.sh
            if [ $# -gt 1 ]; then shift; fi
            ;;
        --lang=*) ;;
        -h | --help | help)
            usage
            exit 0
            ;;
        *)
            bad 'Unknown argument: %s' "$1" >&2
            usage >&2
            exit 64
            ;;
    esac
    shift
done

OLD_REPO="efiscal/servicii-si-produse"
NEW_REPO="efiscal/ecc-ps-acps"
STACK_FILES_RE='^(docker-compose\.yml|\.env|docker/)'

# --short: one line for update.sh (short), nothing else: the other lines print nothing.
if [ "$SHORT" = 1 ]; then
    say() { :; }
    ok() { :; }
    warn() { :; }
    bad() { :; }
    info() { :; }
    item() { :; }
    ui_title() { :; }
    spin_start() { :; }
    spin_text() { :; }
    spin_stop() { :; }
fi
# short FORMAT [ARGS...]: the line for update.sh, without the time (update.sh adds its own).
short() {
    [ "$SHORT" = 1 ] || return 0
    _t "$@"
    printf '%s\n' "$UI_T"
}
# fail CODE FORMAT [ARGS...]: the error, then exit CODE.
fail() {
    local code=$1
    shift
    if [ "$SHORT" = 1 ]; then
        _t "$@"
        printf '%s\n' "$UI_T"
    else
        _ui_spin_kill
        bad "$@"
    fi
    exit "$code"
}
# ask_letters FORMAT [ARGS...]: a question answered by a letter, with the time; into CHOICE.
CHOICE=""
ask_letters() {
    local ts
    _ui_spin_kill
    _t "$@"
    printf -v ts '%(%H:%M:%S)T' -1
    read -r -p "${C_DIM}[$ts]${C_RST} $UI_T " CHOICE || CHOICE=a
}

# git as the folder's owner when run by root, so nothing in .git becomes root's.
GIT=(git)
setup_git() {
    command -v git >/dev/null 2>&1 || fail 3 'git is not installed on this server.'
    [ -e "$ROOT/.git" ] || fail 3 '%s is not a git clone: only a package cloned with git clone can be updated.' "$ROOT"
    local owner me
    owner=$(stat -c %U "$ROOT/.git")
    me=$(id -un)
    if [ "$(id -u)" = 0 ] && [ "$owner" != root ] && [ "$owner" != UNKNOWN ]; then
        command -v runuser >/dev/null 2>&1 || fail 2 'runuser is missing; run it without sudo, as %s.' "$owner"
        GIT=(runuser -u "$owner" -- git)
    elif [ "$(id -u)" != 0 ] && [ "$owner" != "$me" ]; then
        fail 2 'The folder belongs to %s: run it as %s or with sudo.' "$owner" "$owner"
    fi
    if [ ! -t 0 ]; then export GIT_TERMINAL_PROMPT=0; fi
}
g() { "${GIT[@]}" -C "$ROOT" "$@"; }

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
    local base=$1 loc=$2 rem=$3 out=$4 k v line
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
    for k in ${mine[@]+"${mine[@]}"}; do
        local lv="${L[$k]-$NONE}" rv="${R[$k]-$NONE}" bv="${B[$k]-$NONE}"
        if [ "$rv" = "$bv" ] || [ "$rv" = "$lv" ]; then
            PICK[$k]=local
            continue
        fi
        # Both sides changed it, differently.
        [ "$lv" != "$NONE" ] || lv=$(t '<deleted>')
        [ "$rv" != "$NONE" ] || rv=$(t '<deleted>')
        [ "$bv" != "$NONE" ] || bv=$(t '<did not exist>')
        if [ "${ECC_ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then
            bad '%s: %s was changed both here and on GitHub (yours: %s; GitHub: %s).' "$REL" "$k" "$lv" "$rv"
            return 1
        fi
        printf '\n'
        info '%s: the key %s was changed on both sides:' "$REL" "$k"
        item 'before:      %s' "$bv"
        item 'yours:       %s' "$lv"
        item 'on GitHub:   %s' "$rv"
        while true; do
            ask_letters 'Keep your value (l), take the value from GitHub (g) or stop the update (a)? [l/g/a]'
            case "$CHOICE" in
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
    for k in ${mine[@]+"${mine[@]}"}; do
        [ -n "${seen[$k]:-}" ] && continue
        [ "${PICK[$k]:-}" = local ] && [ -n "${L[$k]+x}" ] && printf '%s=%s\n' "$k" "${L[$k]}" >>"$out"
    done
    return 0
}

# merge_text BASE LOCAL REMOTE OUT: git merge-file; on conflicting lines, a question.
# merge-file only reads three files and writes stdout, so it runs as the current user: as the
# folder's owner (runuser) it could not read root's temporary files.
merge_text() {
    local base=$1 loc=$2 rem=$3 out=$4 n
    n=0
    git merge-file -p "$loc" "$base" "$rem" >"$out" 2>/dev/null || n=$?
    [ "$n" = 0 ] && return 0
    if [ "${ECC_ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then
        bad '%s: the same lines were changed both here and on GitHub.' "$REL"
        return 1
    fi
    printf '\n'
    info '%s: the same lines were changed both here and on GitHub.' "$REL"
    while true; do
        ask_letters 'Take the GitHub version (g, yours is kept in %s/local/), keep yours (l) or stop (a)? [g/l/a]' "$SNAP"
        case "$CHOICE" in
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

    local branch upstream url new_url="" old new behind ahead lines
    branch=$(g symbolic-ref --short -q HEAD) ||
        fail 2 'You are not on a branch (detached HEAD). Switch to the package branch, for example: %s' 'git checkout v1.2'
    if [ -e "$(g rev-parse --git-path MERGE_HEAD)" ] || [ -d "$(g rev-parse --git-path rebase-merge)" ] ||
        [ -d "$(g rev-parse --git-path rebase-apply)" ]; then
        fail 2 'An unfinished git merge or rebase was left in this folder; finish it or abort it first.'
    fi
    url=$(g remote get-url origin 2>/dev/null) || fail 2 'The clone has no remote named origin.'
    if [[ "$url" == *"$OLD_REPO"* ]]; then new_url=${url/$OLD_REPO/$NEW_REPO}; fi

    ui_title 'The ECC package: %s' "$ROOT"
    info 'Branch: %s   GitHub: %s' "$branch" "$url"
    [ -z "$new_url" ] || info 'The repository was renamed to %s; the address changes with the update.' "$NEW_REPO"

    spin_start 'Asking GitHub what is new...'
    if ! timeout 120 "${GIT[@]}" -C "$ROOT" fetch --prune --quiet origin 2>/dev/null </dev/null; then
        spin_stop -
        fail 2 'Cannot read GitHub (network, proxy or access). Check it with: %s' "git -C '${ROOT}' fetch origin"
    fi
    upstream=$(g rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || upstream="origin/${branch}"
    if ! g rev-parse -q --verify "${upstream}^{commit}" >/dev/null; then
        spin_stop -
        fail 2 'GitHub has no branch %s.' "$branch"
    fi
    spin_text 'Asking GitHub about newer lines...'
    lines=$(newer_lines "$branch" | tr '\n' ' ')
    lines=${lines% }
    spin_stop -

    old=$(g rev-parse HEAD)
    new=$(g rev-parse "$upstream")
    behind=$(g rev-list --count "HEAD..${upstream}")
    ahead=$(g rev-list --count "${upstream}..HEAD")

    if [ "$behind" = 0 ]; then
        [ "$ahead" = 0 ] || info 'You have local commits that are not on GitHub (%d); nothing is new on GitHub.' "$ahead"
        short 'The package is up to date (%s @ %s, %s)%s' "$branch" "$(g rev-parse --short HEAD)" "$(g log -1 --format=%cs HEAD)" \
            "${lines:+; $(t 'GitHub also has the new line %s' "$lines")}"
        ok 'The package is up to date: %s @ %s' "$branch" "$(g log -1 --format='%h, %cs: %s' HEAD)"
        [ -z "$lines" ] || info 'GitHub also has the new line %s. Move to it only together with Fiscal Partner.' "$lines"
        if [ "$MODE" = apply ] && [ -n "$new_url" ]; then
            g remote set-url origin "$new_url" && info 'GitHub address updated: %s' "$new_url"
        fi
        return 0
    fi

    if [ "$ahead" != 0 ]; then
        fail 2 'The branch %s has local commits (%d) and new changes on GitHub (%d): they went apart. It is not updated automatically; ask for help at %s.' \
            "$branch" "$ahead" "$behind" 'support@fiscalpartner.md'
    fi

    if [ "$SHORT" = 1 ]; then
        short 'New changes on GitHub: %d (%s: %s → %s)%s' "$behind" "$branch" "$(g rev-parse --short HEAD)" "$(g rev-parse --short "$upstream")" \
            "${lines:+; $(t 'there is also the new line %s' "$lines")}"
        exit 10
    fi

    warn 'New changes on GitHub on %s: %d' "$branch" "$behind"
    g log --format='%h  %cs  %s' -n 20 "HEAD..${upstream}" | indent
    [ "$behind" -le 20 ] || item '... and %d more' $((behind - 20))

    local -a incoming=() modified=() overlap=() added_untracked=()
    local f gone
    mapfile -t incoming < <(g diff --name-only HEAD "$upstream")
    mapfile -t modified < <(g diff --name-only HEAD)
    info 'Files that change:'
    for f in ${incoming[@]+"${incoming[@]}"}; do
        if [[ "$f" =~ $STACK_FILES_RE ]]; then item '%s   (the ECC configuration)' "$f"; else item '%s' "$f"; fi
    done
    for f in ${incoming[@]+"${incoming[@]}"}; do
        if grep -qxF -- "$f" < <(printf '%s\n' ${modified[@]+"${modified[@]}"}); then
            # Deleted here and changed on GitHub: no merge makes sense; the person decides.
            if [ ! -e "$f" ]; then
                gone="git checkout -- ${f}"
                if [ "$MODE" = check ]; then
                    warn '%s: you deleted it here, and GitHub changed it. Bring it back with: %s' "$f" "$gone"
                    continue
                fi
                fail 2 '%s: you deleted it here, and GitHub changed it. Bring it back with: %s   then run this again. Nothing was changed.' "$f" "$gone"
            fi
            overlap+=("$f")
        elif [ -e "$f" ] && ! g cat-file -e "HEAD:$f" 2>/dev/null; then
            added_untracked+=("$f")
        fi
    done
    if [ "${#modified[@]}" -gt 0 ]; then
        info 'Local changes (they are kept): %s' "${modified[*]}"
        [ "${#overlap[@]}" -eq 0 ] || info 'Changed on GitHub too, they are merged: %s' "${overlap[*]}"
    fi
    [ "${#added_untracked[@]}" -eq 0 ] ||
        info 'Local files with the same name as new ones from GitHub (moved aside): %s' "${added_untracked[*]}"
    [ -z "$lines" ] || info 'GitHub also has the new line %s. Move to it only together with Fiscal Partner.' "$lines"

    if [ "$MODE" = check ]; then
        info 'To update: %s' './bin/git-update.sh'
        exit 10
    fi

    if ! ask_yes 'Update the package now?'; then
        info 'Nothing was changed.'
        exit 0
    fi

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
    for f in ${overlap[@]+"${overlap[@]}"}; do
        REL=$f
        mkdir -p "$SNAP/merged/$(dirname "$f")" "$SNAP/local/$(dirname "$f")"
        cp -a "$f" "$SNAP/local/$f"
        base=$(mktemp)
        rem=$(mktemp)
        g show "HEAD:$f" >"$base" 2>/dev/null || : >"$base"
        if ! g show "${upstream}:$f" >"$rem" 2>/dev/null; then
            rm -f "$base" "$rem"
            fail 2 '%s: GitHub deleted it, and you changed it here. Your copy: %s. Nothing was changed.' "$f" "$SNAP/local/$f"
        fi
        m="$SNAP/merged/$f"
        if [[ "$(basename "$f")" == *.env ]] || [ "$(basename "$f")" = .env ]; then
            merge_env "$base" "$f" "$rem" "$m" || {
                rm -f "$base" "$rem"
                fail 2 'The update stopped; nothing was changed.'
            }
        else
            merge_text "$base" "$f" "$rem" "$m" || {
                rm -f "$base" "$rem"
                fail 2 'The update stopped; nothing was changed.'
            }
        fi
        rm -f "$base" "$rem"
    done

    # From here on: any failure puts everything back as it was.
    restore_state() {
        bad 'The update did not succeed; putting everything back as it was.'
        g reset -q --hard "$old" || true
        if [ -s "$SNAP/local.patch" ]; then g apply --binary "$ROOT/$SNAP/local.patch" || true; fi
        for f in ${added_untracked[@]+"${added_untracked[@]}"}; do
            [ -e "$SNAP/untracked/$f" ] && mkdir -p "$(dirname "$f")" && mv "$SNAP/untracked/$f" "$f"
        done
        ecc_log "git-update: FAILED, put back at $(g rev-parse --short "$old")"
    }

    for f in ${added_untracked[@]+"${added_untracked[@]}"}; do
        mkdir -p "$SNAP/untracked/$(dirname "$f")"
        mv "$f" "$SNAP/untracked/$f"
    done
    if [ "${#overlap[@]}" -gt 0 ]; then
        g checkout -q -- "${overlap[@]}"
    fi
    if ! g merge -q --ff-only "$upstream" 2>"$SNAP/merge.err"; then
        indent <"$SNAP/merge.err"
        restore_state
        exit 2
    fi
    for f in ${overlap[@]+"${overlap[@]}"}; do
        if ! cat "$SNAP/merged/$f" >"$f"; then
            restore_state
            exit 2
        fi
    done
    if [ -n "$new_url" ]; then
        g remote set-url origin "$new_url" && info 'GitHub address updated: %s' "$new_url"
    fi

    ok 'The package is updated: %s %s → %s (%s), in %s.' "$branch" "$(g rev-parse --short "$old")" "$(g rev-parse --short HEAD)" \
        "$(g log -1 --format=%cs HEAD)" "$(ui_elapsed)"
    [ "${#overlap[@]}" -eq 0 ] || ok 'Your changes were merged into: %s (the copies from before: %s/local/)' "${overlap[*]}" "$SNAP"
    [ "${#added_untracked[@]}" -eq 0 ] || warn 'Your files with the same name as the new ones are in %s/untracked/' "$SNAP"
    ecc_log "git-update: ${branch} $(g rev-parse --short "$old") -> $(g rev-parse --short HEAD) (${behind} change(s))${overlap:+, merged: ${overlap[*]}}"

    local stack_changed=0
    for f in ${incoming[@]+"${incoming[@]}"}; do [[ "$f" =~ $STACK_FILES_RE ]] && stack_changed=1; done
    if [ "$stack_changed" = 1 ]; then
        warn 'The ECC configuration changed (docker-compose.yml, .env or docker/); it reaches ECC at the next start. Apply it now safely (backup, maintenance, checks, rollback):'
        item '%s' 'sudo ./bin/update.sh apply'
    fi
    return 0
}

main "$@"
exit 0
