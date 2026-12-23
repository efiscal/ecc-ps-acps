#!/bin/bash
#
# What the package's scripts print for a person: the language, lines that start with the local
# time, steps with their durations, a live line while a long wait runs, and the questions. Sourced
# by _common.sh, _ecc.sh and diag.sh. It needs bash 4.2 and nothing else (no docker, no jq), so it
# works on a broken install too.
#
# Lines: say, ok, warn, bad, info, item, step and die take a printf format in English and its
# arguments:
#     ok 'Archive %s checked.' "$archive"
# The English format is the key of its translation in bin/lang/<language>.sh, one line per message:
#     m 'Archive %s checked.' 'Arhiva %s este verificată.'
# Change an English format and its translations must change with it: bin/lang/check.py lists the
# missing ones. A format is a single-quoted literal (the checker reads them from the scripts); a
# literal % is written %%. Raw text (a command's output, a name) goes through '%s'.
#
# The language, the first one found: --lang xx on the command line, the variable ECC_LANG, the
# file .ecc-lang in the package's folder (./bin/lang.sh ro writes it), else English.
# Languages: en, ro, ru, uk (ua is taken as uk).

[ -n "${_UI_LOADED:-}" ] && return 0
_UI_LOADED=1

UI_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UI_LANGS="en ro ru uk"
UI_MAIN_PID=$$
UI_T0=$SECONDS
UI_T="" UI_DUR="" UI_CLR=""
declare -gA MSG=()

# ---------------------------------------------------------------------------------------------
# Colours and symbols

ui_init() {
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
        C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_CYN=$'\e[36m' C_BLD=$'\e[1m' C_DIM=$'\e[2m' C_RST=$'\e[0m'
    else
        C_RED="" C_GRN="" C_YEL="" C_CYN="" C_BLD="" C_DIM="" C_RST=""
    fi
    case "$(locale charmap 2>/dev/null)" in
        UTF-8 | utf8) S_OK="✔" S_WARN="⚠" S_ERR="✖" S_INFO="ℹ" UI_FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) ;;
        *) S_OK="OK" S_WARN="!!" S_ERR="XX" S_INFO="i" UI_FRAMES=('|' '/' '-' '\') ;;
    esac
}
ecc_ui_init() { ui_init; }
ui_init

# ---------------------------------------------------------------------------------------------
# Language

# m ENGLISH TRANSLATION: one entry of a catalog (bin/lang/<language>.sh).
m() { MSG["$1"]=$2; }

# The language code of a name (ro, RO, ro_RO.UTF-8, ua...), or failure.
ui_lang_norm() {
    local l=${1,,}
    l=${l%%[_.-]*}
    [ "$l" = ua ] && l=uk
    case " $UI_LANGS " in
        *" $l "*) printf '%s' "$l" ;;
        *) return 1 ;;
    esac
}

# Sets the language and loads its catalog. Exported, so a script started by this one (update.sh
# runs backup.sh) speaks the same language.
ui_lang_set() {
    local l
    if ! l=$(ui_lang_norm "${1:-en}"); then
        printf 'Unknown language "%s": English is used. Languages: %s.\n' "${1:-}" "$UI_LANGS" >&2
        l=en
    fi
    ECC_LANG=$l
    export ECC_LANG
    MSG=()
    if [ "$l" != en ] && [ -f "$UI_ROOT/bin/lang/$l.sh" ]; then
        # shellcheck source=/dev/null
        source "$UI_ROOT/bin/lang/$l.sh"
    fi
}

# --lang xx / --lang=xx among the script's arguments (this file is sourced at the top of the
# script, so "$@" are its arguments; each script also skips --lang in its own parsing), then
# ECC_LANG, then .ecc-lang. UI_LANG_FROM says which one: arg, env, file, resume or default.
# shellcheck disable=SC2034 # UI_LANG_FROM is read by update.sh (lang_hint)
_ui_lang_pick() {
    local a l="" prev=""
    UI_LANG_FROM=default
    for a in "$@"; do
        [ "$prev" = --lang ] && l=$a
        case "$a" in --lang=*) l=${a#--lang=} ;; esac
        prev=$a
    done
    if [ -n "$l" ]; then
        UI_LANG_FROM=arg
    elif [ -n "${ECC_LANG:-}" ]; then
        l=$ECC_LANG
        UI_LANG_FROM='env'
    elif [ -r "$UI_ROOT/.ecc-lang" ]; then
        read -r l <"$UI_ROOT/.ecc-lang" || true
        UI_LANG_FROM='file'
    elif [ -n "${ECC_UPDATE_TS:-}" ]; then
        # update.sh started again by the update.sh of a package older than the languages: that one
        # spoke Romanian and did not export ECC_LANG, so the same update goes on in Romanian.
        l=ro
        UI_LANG_FROM=resume
    fi
    ui_lang_set "${l:-en}"
}
_ui_lang_pick "$@"

# ui_help NAME: a script's help in the chosen language (bin/lang/help/<language>/NAME.txt), else
# the English one, read from the input (the script's heredoc).
ui_help() {
    local f="$UI_ROOT/bin/lang/help/$ECC_LANG/$1.txt"
    if [ "$ECC_LANG" != en ] && [ -f "$f" ]; then
        cat "$f"
    else
        cat
    fi
}

# ---------------------------------------------------------------------------------------------
# Text

# _t FORMAT [ARGS...]: FORMAT in the chosen language, formatted with ARGS, into UI_T.
_t() {
    local f=$1
    shift
    # shellcheck disable=SC2059 # the format is the message
    printf -v UI_T -- "${MSG[$f]:-$f}" "$@"
}
# t FORMAT [ARGS...]: the same, printed (for "$(t ...)").
t() {
    _t "$@"
    printf '%s' "$UI_T"
}

# A duration in seconds, into UI_DUR: «45 s», «2 min 03 s», «1 h 02 min».
_ui_dur() {
    local s=${1:-0}
    if ((s < 60)); then
        _t '%d s' "$s"
    elif ((s < 3600)); then
        _t '%d min %02d s' $((s / 60)) $((s % 60))
    else
        _t '%d h %02d min' $((s / 3600)) $((s % 3600 / 60))
    fi
    UI_DUR=$UI_T
}
# Since the script started, as text.
ui_elapsed() {
    _ui_dur $((SECONDS - UI_T0))
    printf '%s' "$UI_DUR"
}

# ---------------------------------------------------------------------------------------------
# Lines: [HH:MM:SS] then the text

_ui_line() {
    local ts
    printf -v ts '%(%H:%M:%S)T' -1
    printf '%s%s[%s]%s %s%s\n' "$UI_CLR" "$C_DIM" "$ts" "$C_RST" "$1" "$2"
}

say() {
    _t "$@"
    _ui_line "" "$UI_T"
}
ok() {
    _t "$@"
    _ui_line "  $C_GRN$S_OK$C_RST " "$UI_T"
}
warn() {
    _t "$@"
    _ui_line "  $C_YEL$S_WARN$C_RST " "$UI_T"
}
bad() {
    _t "$@"
    _ui_line "  $C_RED$S_ERR$C_RST " "$UI_T"
}
info() {
    _t "$@"
    _ui_line "  $S_INFO " "$UI_T"
}
# A detail under the line before it.
item() {
    _t "$@"
    _ui_line "    " "$UI_T"
}
# Lines of a command's output, indented, without the time.
indent() { sed 's/^/        /'; }

# die FORMAT [ARGS...]: the error, then exit 1. die_code CODE FORMAT [ARGS...]: another exit code.
die() { die_code 1 "$@"; }
die_code() {
    local code=$1
    shift
    _ui_spin_kill
    _t "$@"
    local msg=$UI_T
    _t 'ERROR:'
    _ui_line "$C_RED$UI_T$C_RST " "$msg" >&2
    exit "$code"
}

# ---------------------------------------------------------------------------------------------
# Steps and their durations

UI_STEP_NAME=""
UI_STEP_T0=0
UI_STEP_NAMES=()
UI_STEP_SECS=()

# step FORMAT [ARGS...]: a new step; the one before it ends and shows how long it took.
step() {
    _ui_step_close
    _t "$@"
    UI_STEP_NAME=$UI_T
    UI_STEP_T0=$SECONDS
    printf '\n'
    _ui_line "$C_BLD==> " "$UI_T$C_RST"
}

# step_end: the step ends here (its «Step took» line), when no other step follows.
step_end() { _ui_step_close; }

# ui_head FORMAT [ARGS...]: a header like a step's, not timed (the result at the end).
ui_head() {
    _ui_step_close
    _t "$@"
    printf '\n'
    _ui_line "$C_BLD==> " "$UI_T$C_RST"
}

# UI_STEP_TIMES=0: no «Step took» line (a quick check); the durations are still kept.
_ui_step_close() {
    [ -n "$UI_STEP_NAME" ] || return 0
    local d=$((SECONDS - UI_STEP_T0))
    UI_STEP_NAMES+=("$UI_STEP_NAME")
    UI_STEP_SECS+=("$d")
    UI_STEP_NAME=""
    [ "${UI_STEP_TIMES:-1}" = 1 ] || return 0
    _ui_dur "$d"
    _t 'Step took %s.' "$UI_DUR"
    _ui_line "  $C_DIM" "$UI_T$C_RST"
}

# ui_title FORMAT [ARGS...]: the first line of a command, in bold, with the server and the date.
ui_title() {
    _t "$@"
    printf '\n%s%s%s  (%s, %s)\n' "$C_BLD" "$UI_T" "$C_RST" "$(hostname 2>/dev/null || echo '?')" "$(date '+%Y-%m-%d %H:%M')"
}

# The letters of a UTF-8 TEXT, in UI_LEN, whatever the locale: in C or POSIX (cron, a shell without
# LANG) bash counts bytes, and a letter like ș or ж is two. Each letter has exactly one byte outside
# 0x80-0xBF; LC_ALL=C here (local to the function) makes the pattern match bytes.
_ui_len() {
    local LC_ALL=C s=$1
    s=${s//[$'\x80'-$'\xbf']/}
    UI_LEN=${#s}
}

# The first MAX letters of a UTF-8 TEXT, in UI_CUT, whatever the locale (never half a letter).
_ui_cut() {
    local LC_ALL=C s=$1 max=$2 i n=0
    for ((i = 0; i < ${#s}; i++)); do
        case ${s:i:1} in
            [$'\x80'-$'\xbf']) ;;
            *) ((++n > max)) && break ;;
        esac
    done
    UI_CUT=${s:0:i}
}

# TEXT padded with spaces to WIDTH letters (printf pads bytes, not letters).
_ui_pad() {
    local s=$1 w=$2
    _ui_len "$s"
    printf '%s%*s' "$s" $((w > UI_LEN ? w - UI_LEN : 0)) ''
}

# The steps with their durations, then the total since the script started. The names are never
# cut: bin/lang/check.py keeps every step's name within 56 letters, in every language, so the
# table fits 80 columns.
ui_summary() {
    _ui_step_close
    local i n w=0
    if [ "${#UI_STEP_NAMES[@]}" -gt 0 ]; then
        for n in "${UI_STEP_NAMES[@]}"; do
            _ui_len "$n"
            ((UI_LEN > w)) && w=$UI_LEN
        done
        printf '\n'
        _t 'Durations'
        _ui_line "$C_BLD==> " "$UI_T$C_RST"
        for i in "${!UI_STEP_NAMES[@]}"; do
            _ui_dur "${UI_STEP_SECS[$i]}"
            printf '           %s  %s\n' "$(_ui_pad "${UI_STEP_NAMES[$i]}" "$w")" "$UI_DUR"
        done
    fi
    _ui_dur $((SECONDS - UI_T0))
    _t 'Total'
    printf '           %s%s  %s%s\n' "$C_BLD" "$(_ui_pad "$UI_T" "$w")" "$UI_DUR" "$C_RST"
}

# ---------------------------------------------------------------------------------------------
# The live line: «[12:21:57]   ⠹ Stopping the database... 0:42», drawn again 5 times a second by a
# background process until spin_stop, so a long wait shows that the script is alive. Only on a
# terminal (and not with ECC_NO_SPIN=1); otherwise the text once, then the result. The command
# runs in the script itself, not in the background: its variables and its exit code stay.

UI_SPIN_PID=""
UI_SPIN_FILE=""
UI_SPIN_T0=0
UI_SPIN_TXT=""

_ui_spin_on() { [ -t 1 ] && [ -z "${ECC_NO_SPIN:-}" ] && [ "${TERM:-dumb}" != dumb ]; }

# spin_start FORMAT [ARGS...]
spin_start() {
    _ui_spin_kill
    _t "$@"
    UI_SPIN_TXT=$UI_T
    printf -v UI_SPIN_T0 '%(%s)T' -1
    if _ui_spin_on && UI_SPIN_FILE=$(mktemp "${TMPDIR:-/tmp}/ecc-spin.XXXXXX" 2>/dev/null); then
        printf '%s\n' "$UI_SPIN_TXT" >"$UI_SPIN_FILE"
        local cols
        cols=$(tput cols 2>/dev/null) || cols=100
        _ui_spin_loop "$UI_SPIN_T0" "$UI_SPIN_FILE" $((cols > 40 ? cols - 22 : 30)) &
        UI_SPIN_PID=$!
        UI_CLR=$'\r\e[K'
    else
        UI_SPIN_FILE=""
        _ui_line "  $S_INFO " "$UI_SPIN_TXT"
    fi
}

# spin_text FORMAT [ARGS...]: another text on the live line (without a terminal: printed).
spin_text() {
    _t "$@"
    if [ -n "$UI_SPIN_PID" ] && [ -n "$UI_SPIN_FILE" ]; then
        printf '%s\n' "$UI_T" >"$UI_SPIN_FILE.n" && mv -f "$UI_SPIN_FILE.n" "$UI_SPIN_FILE"
    else
        _ui_line "  $S_INFO " "$UI_T"
    fi
}

# spin_stop [ok|warn|bad|-] [FORMAT ARGS...]: ends the live line and prints the result with the
# time it took (the text of spin_start when no FORMAT); «-» prints nothing. The time goes before
# the final . or : («Archived app (12 s).»), and replaces a final ... («Checking x (3 s)»). A text
# that already ends in a parenthesis takes the time inside it: «… (the migration, 9 s).»
spin_stop() {
    local kind=${1:--} now txt end=""
    if [ $# -gt 0 ]; then shift; fi
    printf -v now '%(%s)T' -1
    _ui_spin_kill
    if [ "$kind" = - ]; then return 0; fi
    if [ $# -gt 0 ]; then
        _t "$@"
        txt=$UI_T
    else
        txt=$UI_SPIN_TXT
    fi
    case "$txt" in
        *...) txt=${txt%...} ;;
        *[.:]) end=${txt: -1} txt=${txt%?} ;;
    esac
    _ui_dur $((now - UI_SPIN_T0))
    case "$txt" in
        *')') txt="${txt%)}, $UI_DUR)" ;;
        *) txt="$txt ($UI_DUR)" ;;
    esac
    case "$kind" in
        ok) ok '%s%s' "$txt" "$end" ;;
        warn) warn '%s%s' "$txt" "$end" ;;
        *) bad '%s%s' "$txt" "$end" ;;
    esac
}

# spin_run FORMAT [ARGS...] -- COMMAND...: runs COMMAND with a live line, its output kept aside;
# then «✔ text (12 s)», or «✖ text (12 s)» and the last lines of its output. Returns its status.
spin_run() {
    local a=() rc=0 out
    while [ $# -gt 0 ] && [ "$1" != -- ]; do
        a+=("$1")
        shift
    done
    [ $# -gt 0 ] && shift
    out=$(mktemp "${TMPDIR:-/tmp}/ecc-out.XXXXXX")
    spin_start "${a[@]}"
    "$@" >"$out" 2>&1 </dev/null || rc=$?
    if [ "$rc" = 0 ]; then
        spin_stop ok
    else
        spin_stop bad
        tail -n 8 "$out" | indent
    fi
    rm -f "$out"
    return "$rc"
}

_ui_spin_loop() {
    local t0=$1 file=$2 max=$3 i=0 now el txt ts
    trap 'exit 0' TERM
    printf -v ts '%(%H:%M:%S)T' "$t0"
    while kill -0 "$UI_MAIN_PID" 2>/dev/null; do
        read -r txt 2>/dev/null <"$file" || true
        _ui_len "$txt"
        if ((UI_LEN > max)); then
            _ui_cut "$txt" $((max - 1))
            txt="$UI_CUT…"
        fi
        printf -v now '%(%s)T' -1
        el=$((now - t0))
        printf '\r\e[K%s[%s]%s   %s%s%s %s %s%d:%02d%s' "$C_DIM" "$ts" "$C_RST" "$C_CYN" "${UI_FRAMES[i]}" "$C_RST" \
            "$txt" "$C_DIM" $((el / 60)) $((el % 60)) "$C_RST"
        i=$(((i + 1) % ${#UI_FRAMES[@]}))
        sleep 0.2
    done
    # The script ended without spin_stop (set -e, a signal): no spinner frame left behind.
    printf '\r\e[K'
}

_ui_spin_kill() {
    if [ -n "$UI_SPIN_PID" ]; then
        kill "$UI_SPIN_PID" 2>/dev/null || true
        wait "$UI_SPIN_PID" 2>/dev/null || true
        UI_SPIN_PID=""
        printf '\r\e[K'
    fi
    if [ -n "$UI_SPIN_FILE" ]; then
        rm -f "$UI_SPIN_FILE" "$UI_SPIN_FILE.n"
        UI_SPIN_FILE=""
    fi
    UI_CLR=""
}

# ---------------------------------------------------------------------------------------------
# Questions

# ask_yes FORMAT [ARGS...]: the default is YES (Enter); ask_no: the default is NO. With
# ECC_ASSUME_YES=1 (--yes) or without a terminal, the default is taken and printed, so a log shows
# what was decided. Yes is y, d (da), д (да) or т (так), small or capital; anything else is no.
ask_yes() { _ecc_ask Y "$@"; }
ask_no() { _ecc_ask N "$@"; }
_ecc_ask() {
    local def=$1 q hint why reply ts letters
    shift
    _ui_spin_kill
    _t "$@"
    q=$UI_T
    if [ "$def" = Y ]; then _t '[Y/n]'; else _t '[y/N]'; fi
    hint=$UI_T
    printf -v ts '%(%H:%M:%S)T' -1
    if [ "${ECC_ASSUME_YES:-0}" = 1 ] || [ ! -t 0 ]; then
        if [ "${ECC_ASSUME_YES:-0}" = 1 ]; then
            why=--yes
        else
            _t 'no terminal'
            why=$UI_T
        fi
        # The answer taken is printed in the hint's language: [D/n] -> d, [д/Н] -> н. Pattern
        # cuts, not ${x:1:1}: in the C locale (cron, a bare sudo) a Cyrillic letter is 2 bytes.
        letters=${hint#\[}
        letters=${letters%\]}
        if [ "$def" = Y ]; then
            reply=${letters%%/*}
            printf '%s[%s]%s %s %s %s (%s)\n' "$C_DIM" "$ts" "$C_RST" "$q" "$hint" "${reply,,}" "$why"
            return 0
        fi
        reply=${letters#*/}
        printf '%s[%s]%s %s %s %s (%s)\n' "$C_DIM" "$ts" "$C_RST" "$q" "$hint" "${reply,,}" "$why"
        return 1
    fi
    read -r -p "${C_DIM}[$ts]${C_RST} $q $hint " reply || reply=""
    [ -n "$reply" ] || reply=$def
    case "$reply" in
        y* | Y* | d* | D* | д* | Д* | т* | Т*) return 0 ;;
        *) return 1 ;;
    esac
}
