#!/usr/bin/env python3
"""Checks the translations of the package's scripts. Changes nothing.

    python3 bin/lang/check.py            every language
    python3 bin/lang/check.py ro         one language

It reads the English formats the scripts pass to say, ok, warn, bad, info, item, step, die,
die_code, spin_start, spin_text, spin_stop, spin_run, ask_yes, ask_no, ui_title, ui_head, t, _t,
abort_update, fail_update, and git-update.sh's short, fail and ask_letters (bin/*.sh), then each
catalog bin/lang/<language>.sh, and reports:

  - a format with no translation in a catalog (the English one is shown instead);
  - a translation whose %s / %d / %02d / %% differ from its format's, or come in another order;
  - a catalog line that is not  m 'English' 'Translation'  (bash -n checks the file too);
  - a translation no script uses any more (a format changed and its old entry stayed);
  - a message written in double quotes (it is never translated: the format must be '...');
  - a help (ui_help NAME) with no bin/lang/help/<language>/NAME.txt;
  - a step's name (step '...'), in English or translated, longer than 56 letters with each %s
    counted as a date-time (19 letters): the table of durations at the end (ui_summary) shows
    the names whole and must fit 80 columns.

Exit code: 0 when nothing is missing or wrong, 1 otherwise. Python 3.6 or newer, no modules.
"""

import os
import re
import subprocess
import sys

BIN = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LANG_DIR = os.path.join(BIN, "lang")
LANGS = ["ro", "ru", "uk"]

FUNCS = (
    "say|ok|warn|bad|info|item|step|die|spin_start|spin_text|spin_run|ask_yes|ask_no|"
    "ui_title|ui_head|t|_t|abort_update|fail_update|short|ask_letters"
)
START = r"(?:^|(?<=[\s;(|&{]))"
CALL = re.compile(START + r"(?:" + FUNCS + r")\s+'([^']*)'")
# die_code and git-update.sh's fail take the exit code first.
CALL_CODE = re.compile(START + r"(?:die_code|fail)\s+\S+\s+'([^']*)'")
CALL_STOP = re.compile(START + r"spin_stop\s+(?:ok|warn|bad|-)\s+'([^']*)'")
DOUBLE = re.compile(START + r"(?:" + FUNCS + r")\s+\"[^\"$]*[A-Za-z]")
HELP = re.compile(START + r"ui_help\s+([A-Za-z0-9_-]+)")
STEP = re.compile(START + r"step\s+'([^']*)'")
# The longest step name the table of durations takes: 11 spaces + name + 2 + "1 min 02 s" <= 80.
STEP_MAX = 56
PLACEHOLDER = re.compile(r"%(?:%|[-0-9.]*[sd])")
ENTRY = re.compile(r"^m '([^']*)' '([^']*)'\s*$")


def has_words(fmt):
    """A format worth translating: letters remain once the placeholders are gone."""
    return re.search(r"[A-Za-z]", PLACEHOLDER.sub("", fmt)) is not None


def scripts():
    for name in sorted(os.listdir(BIN)):
        if name.endswith(".sh"):
            yield name, os.path.join(BIN, name)


def used_formats():
    """{format: [script:line, ...]}, the helps used, and the double-quoted messages."""
    used, helps, doubles, steps = {}, set(), [], {}
    for name, path in scripts():
        with open(path, encoding="utf-8") as f:
            for n, line in enumerate(f, 1):
                s = line.strip()
                if s.startswith("#"):
                    continue
                for rx in (CALL, CALL_CODE, CALL_STOP):
                    for m in rx.finditer(line):
                        if has_words(m.group(1)):
                            used.setdefault(m.group(1), []).append("%s:%d" % (name, n))
                for m in STEP.finditer(line):
                    steps.setdefault(m.group(1), "%s:%d" % (name, n))
                for m in HELP.finditer(line):
                    helps.add(m.group(1))
                if name != "_ui.sh" and DOUBLE.search(line):
                    doubles.append("%s:%d: %s" % (name, n, s[:100]))
    return used, helps, doubles, steps


def shown_len(fmt):
    """The letters a step's name takes in the table of durations: %s as a date-time, %d as 2 digits."""
    s = re.sub(r"%[-0-9.]*s", "x" * 19, fmt)
    s = re.sub(r"%[-0-9.]*d", "00", s)
    return len(s.replace("%%", "%"))


def read_catalog(lang):
    """{format: translation}, and the problems of the file itself."""
    path = os.path.join(LANG_DIR, lang + ".sh")
    entries, problems, seen = {}, [], {}
    if not os.path.isfile(path):
        return None, ["%s.sh does not exist" % lang]
    r = subprocess.run(["bash", "-n", path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       universal_newlines=True)
    if r.returncode != 0:
        problems.append("bash -n: " + r.stdout.strip())
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            m = ENTRY.match(s)
            if not m:
                problems.append("line %d is not  m 'English' 'Translation': %s" % (n, s[:90]))
                continue
            key, val = m.group(1), m.group(2)
            if key in seen and entries[key] != val:
                problems.append("line %d: «%s» is translated twice (line %d)" % (n, key[:60], seen[key]))
            seen.setdefault(key, n)
            entries[key] = val
            if PLACEHOLDER.findall(key) != PLACEHOLDER.findall(val):
                problems.append("line %d: the placeholders differ: %s  →  %s" % (
                    n, " ".join(PLACEHOLDER.findall(key)) or "none", " ".join(PLACEHOLDER.findall(val)) or "none"))
    return entries, problems


def main():
    langs = sys.argv[1:] or LANGS
    for l in langs:
        if l not in LANGS:
            print("Unknown language %s; the languages: %s" % (l, " ".join(LANGS)))
            return 64
    used, helps, doubles, steps = used_formats()
    bad = False
    print("Formats used by the scripts: %d; helps: %s" % (len(used), " ".join(sorted(helps))))
    if doubles:
        bad = True
        print("\nMessages in double quotes (never translated; write the format in '...'):")
        for d in doubles:
            print("  " + d)
    long_en = [k for k in steps if shown_len(k) > STEP_MAX]
    if long_en:
        bad = True
        print("\nStep names longer than %d letters (the table of durations):" % STEP_MAX)
        for k in long_en:
            print("  %d  «%s»  (%s)" % (shown_len(k), k, steps[k]))
    for lang in langs:
        entries, problems = read_catalog(lang)
        print("\n== %s" % lang)
        if entries is None:
            bad = True
            print("  " + problems[0])
            continue
        missing = [k for k in used if k not in entries]
        unused = [k for k in entries if k not in used]
        no_help = [h for h in sorted(helps)
                   if not os.path.isfile(os.path.join(LANG_DIR, "help", lang, h + ".txt"))]
        print("  translated %d of %d" % (len(used) - len(missing), len(used)))
        for p in problems:
            bad = True
            print("  ERROR " + p)
        for k in missing:
            bad = True
            print("  missing: «%s»  (%s)" % (k, used[k][0]))
        for k in steps:
            if k in entries and shown_len(entries[k]) > STEP_MAX:
                bad = True
                print("  ERROR step name longer than %d letters (%d): «%s»" % (STEP_MAX, shown_len(entries[k]), entries[k]))
        for k in unused:
            print("  not used any more: «%s»" % k)
        for h in no_help:
            bad = True
            print("  no help: bin/lang/help/%s/%s.txt" % (lang, h))
    print("\n" + ("Something is missing or wrong (above)." if bad else "Everything is translated."))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
