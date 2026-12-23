#!/bin/bash
#
# Shows or saves the language of the package's messages: the scripts in bin/ and ecc-manager.
# The choice is the file .ecc-lang in the package's folder (one line: en, ro, ru or uk). It is in
# .gitignore, so git-update.sh keeps it. _ui.sh reads, in order: --lang xx on the command line,
# the variable ECC_LANG, .ecc-lang, else English.
#
#     ./bin/lang.sh            the language in use and where it comes from
#     ./bin/lang.sh ro         saves Romanian for this folder
#     ./bin/lang.sh --reset    removes the saved choice

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
# shellcheck source=_ui.sh
source "$ROOT/bin/_ui.sh"
FILE="$ROOT/.ecc-lang"

usage() {
    ui_help lang <<'EOF'
Usage: ./bin/lang.sh [LANGUAGE | --reset]

Shows or saves the language of the messages of the scripts in bin/ and of ecc-manager,
for this folder (the file .ecc-lang, which git-update.sh keeps).

  ./bin/lang.sh            shows the language in use and where it comes from
  ./bin/lang.sh ro         saves Romanian (en, ro, ru, uk; ua is taken as uk)
  ./bin/lang.sh --reset    removes the saved choice: English again

Languages: en English (the default), ro Română, ru Русский, uk Українська.
For one run only: --lang xx on any script, or the variable ECC_LANG=xx.
EOF
}

lang_name() {
    case "$1" in
        en) printf 'English' ;;
        ro) printf 'Română' ;;
        ru) printf 'Русский' ;;
        uk) printf 'Українська' ;;
    esac
}

want=""
skip=0
for a in "$@"; do
    if [ "$skip" = 1 ]; then
        skip=0
        continue
    fi
    case "$a" in
        -h | --help | help)
            usage
            exit 0
            ;;
        --lang) skip=1 ;;
        --lang=*) ;;
        --reset) want=--reset ;;
        -*) die_code 64 'Unknown option: %s (see %s)' "$a" './bin/lang.sh --help' ;;
        *)
            [ -z "$want" ] || die_code 64 'One language only, for example: %s' './bin/lang.sh ro'
            want=$a
            ;;
    esac
done

if [ -z "$want" ]; then
    case "$UI_LANG_FROM" in
        arg) from=$(t 'the option --lang') ;;
        env) from=$(t 'the variable ECC_LANG') ;;
        file) from=$(t 'the file %s' "$FILE") ;;
        resume) from=$(t 'the update in progress') ;;
        *) from=$(t 'the default') ;;
    esac
    ok 'Language: %s (%s), from %s.' "$ECC_LANG" "$(lang_name "$ECC_LANG")" "$from"
    info 'Languages: %s' 'en English, ro Română, ru Русский, uk Українська'
    info 'To change it for this folder: %s   for one run: %s' './bin/lang.sh ro' '--lang ro'
    exit 0
fi

if [ "$want" = --reset ]; then
    if [ -e "$FILE" ]; then
        rm -f "$FILE" || die 'Cannot delete %s (run it as the owner of the folder, or with sudo).' "$FILE"
    fi
    # What is left: the variable ECC_LANG of this shell, else English.
    if [ "$UI_LANG_FROM" = env ]; then ui_lang_set "$ECC_LANG"; else ui_lang_set en; fi
    ok 'The saved language is removed: the scripts speak %s (%s).' "$ECC_LANG" "$(lang_name "$ECC_LANG")"
    exit 0
fi

l=$(ui_lang_norm "$want") || die_code 64 'Unknown language: %s. The languages: %s' "$want" "$UI_LANGS"
env_lang=""
[ "$UI_LANG_FROM" != env ] || env_lang=$ECC_LANG
printf '%s\n' "$l" >"$FILE" 2>/dev/null || die 'Cannot write %s (run it as the owner of the folder, or with sudo).' "$FILE"
# Written by root (sudo): the file belongs to the folder's owner, like the rest of the package.
if [ "$(id -u)" = 0 ]; then chown --reference="$ROOT" "$FILE" 2>/dev/null || true; fi
ui_lang_set "$l"
ok 'Saved: %s (%s), in %s. The scripts in this folder speak it from now on.' "$l" "$(lang_name "$l")" "$FILE"
[ -z "$env_lang" ] || [ "$env_lang" = "$l" ] ||
    warn 'The variable ECC_LANG=%s is set in this shell and wins over the saved language.' "$env_lang"
