#!/usr/bin/env bash
# check_localization.sh — the localization rules in AGENTS.md, enforced.
#
# Five checks, no build required:
#
#   1. Every .lproj in OTHER_LOCALES declares the same key set as en. AGENTS.md requires a new key to land
#      in every locale in the same commit; nothing enforced it until now.
#   2. No key is declared twice in one file. A duplicate is silently resolved by
#      whichever line the parser reads last, so the visible string stops matching
#      the one you edited.
#   3. Every literal NSLocalizedString("…") key in the Swift sources exists in
#      en.lproj. A key that does not resolve is displayed to the user verbatim —
#      that is how `text_size` and `PUSH_NOTIFICATIONS` reached production screens.
#   4. InfoPlist.strings declares the same keys in every locale, and every
#      *UsageDescription in Info.plist has an entry there. A permission prompt is
#      shown at the moment a person is most suspicious of an app; four of the seven
#      here were English in every locale until 2026-08-16 because nothing compared
#      the two files.
#   5. A translation carries the same format specifiers as its English source, by
#      position and by conversion type. `%@` where the caller passes an Int is not a
#      wrong word on screen, it is a crash or a garbage pointer read, and it only
#      happens in the one locale nobody on the team runs.
#
# Check 3 was a ratchet: twelve keys were already unresolved when this script was
# written and went into BASELINE so the check could be turned on that day. It fails on
# a *new* unresolved key, and on a BASELINE entry that starts resolving. BASELINE has
# been empty since 2026-09-24 (every key on screen got a translation); adding to it is
# not what this file is for.
#
# Check 3 read only `NSLocalizedString("…")` under `ConstructMessenger/` until
# 2026-09-06, which is two blind spots, not one:
#
#   * `LocalizedStringKey("…")` — SwiftUI localizes it identically, and it is what an
#     enum's `displayName` returns. Appearance shipped `"compact"` / `"standard"` /
#     `"large"` and `text_size_footer` with no entry in any locale; all four rendered
#     their own key on screen while this script reported success.
#   * `Construct Desktop/` was never scanned at all.
#
# One form stays invisible and cannot be grepped: a bare literal returned from a
# `-> LocalizedStringKey` property, which is what an enum `displayName` used to be. The
# Appearance enums were converted to return a resolved `String` via `NSLocalizedString`
# so they land in this scan; prefer that shape over a key-typed literal.
#
# Both are covered now, which made twenty-one more already-broken keys visible at once.
# They are seeded into BASELINE the same way and for the same stated reason as the
# original twelve — turning the ratchet on today beats writing twenty-one strings of
# product copy first. That seeding is a one-off with a date on it: appending to
# BASELINE is still not what this file is for.
#
# ja.lproj and fr.lproj used to be exempt from check 1 — "partial translations in
# progress", 922 and 472 of 966 keys, with iOS falling back per missing key. They were
# completed on 2026-08-16 and are now held to the same rule, because the exemption is
# what let them fall behind: nothing reported the gap, so it grew by exactly as much as
# each release added. A locale that is allowed to lag does.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STRINGS="$ROOT/ConstructMessenger"
# Code scanned by check 3. The `.strings` files live only under `$STRINGS`, but Desktop
# reads the same catalogue and must be held to it.
CODE_ROOTS=("$ROOT/ConstructMessenger" "$ROOT/Construct Desktop")
# Every locale the app ships besides en, held to every check below. A locale absent from
# this list is not checked at all: hy-AM shipped on 2026-09-28 without being added here,
# and the next commit's new keys went into the four listed locales only — the script
# reported parity while Armenian screens fell back to English.
OTHER_LOCALES=(ru ja fr hy-AM)
FAIL=0

# Keys used in code that resolve to nothing. Empty since 2026-09-24: the list seeded
# on 2026-08-14 was either given a string in all four locales or pointed at a key that
# already had one (the misspelled `trasncription` included). Fix a new one and do not
# append it here.
BASELINE=$(cat <<'EOF'
EOF
)

keys_of() { grep -oE '^"[^"]+"' "$1" | sed 's/^"//; s/"$//' | sort; }

# ── 1. parity across every locale ─────────────────────────────────────────────
en_keys=$(keys_of "$STRINGS/en.lproj/Localizable.strings" | sort -u)
parity_ok=1
for L in "${OTHER_LOCALES[@]}"; do
    l_keys=$(keys_of "$STRINGS/$L.lproj/Localizable.strings" | sort -u)
    absent=$(comm -23 <(echo "$en_keys") <(echo "$l_keys"))
    extra=$(comm -13 <(echo "$en_keys") <(echo "$l_keys"))
    if [ -n "$absent" ]; then
        echo "✗ in en.lproj but not $L.lproj:"; echo "$absent" | sed 's/^/    /'
        FAIL=1; parity_ok=0
    fi
    if [ -n "$extra" ]; then
        echo "✗ in $L.lproj but not en.lproj — the English entry was removed, so this"
        echo "  one resolves to nothing anyone can read:"; echo "$extra" | sed 's/^/    /'
        FAIL=1; parity_ok=0
    fi
done
[ "$parity_ok" -eq 1 ] && \
    echo "✓ en $(IFS=/; echo "${OTHER_LOCALES[*]}") parity — $(echo "$en_keys" | wc -l | tr -d ' ') keys in each"

# ── 2. duplicates within a file ───────────────────────────────────────────────
for L in en "${OTHER_LOCALES[@]}"; do
    f="$STRINGS/$L.lproj/Localizable.strings"
    [ -f "$f" ] || continue
    dupes=$(keys_of "$f" | uniq -d)
    if [ -n "$dupes" ]; then
        echo "✗ $L.lproj declares a key twice:"; echo "$dupes" | sed 's/^/    /'; FAIL=1
    fi
done
[ "$FAIL" -eq 0 ] && echo "✓ no duplicate keys in any .strings file"

# ── 3. code keys resolve ──────────────────────────────────────────────────────
code_keys=$( { grep -rhoE 'NSLocalizedString\("[^"]+"' --include="*.swift" "${CODE_ROOTS[@]}" \
                 | sed -E 's/NSLocalizedString\("//; s/"$//'
               grep -rhoE 'LocalizedStringKey\("[^"]+"' --include="*.swift" "${CODE_ROOTS[@]}" \
                 | sed -E 's/LocalizedStringKey\("//; s/"$//'
             } | sort -u)
unresolved=$(comm -23 <(echo "$code_keys") <(echo "$en_keys"))
new_unresolved=$(comm -23 <(echo "$unresolved") <(echo "$BASELINE" | sort))

if [ -n "$new_unresolved" ]; then
    echo "✗ NSLocalizedString keys with no entry in en.lproj — these show as raw keys:"
    echo "$new_unresolved" | sed 's/^/    /'
    echo "  Add them to en.lproj and every locale in OTHER_LOCALES."
    FAIL=1
else
    n=$(echo "$unresolved" | grep -c . || true)
    if [ "$n" -eq 0 ]; then
        echo "✓ every localized key used in code has an entry in en.lproj"
    else
        echo "✓ no new unresolved keys ($n known, listed in BASELINE — still shown raw to users)"
    fi
fi

# A fixed key left in BASELINE hides the next regression behind it.
stale=$(comm -12 <(echo "$BASELINE" | sort) <(echo "$en_keys"))
if [ -n "$stale" ]; then
    echo "✗ BASELINE lists keys that now exist — delete them from check_localization.sh:"
    echo "$stale" | sed 's/^/    /'
    FAIL=1
fi

# ── 4. InfoPlist.strings parity, and coverage of Info.plist ───────────────────
info_en="$STRINGS/en.lproj/InfoPlist.strings"
plist="$STRINGS/Info.plist"
info_ok=1
if [ -f "$info_en" ] && [ -f "$plist" ]; then
    info_en_keys=$(keys_of "$info_en" | sort -u)
    for L in "${OTHER_LOCALES[@]}"; do
        f="$STRINGS/$L.lproj/InfoPlist.strings"
        if [ ! -f "$f" ]; then
            echo "✗ $L.lproj has no InfoPlist.strings — its permission prompts are English"
            FAIL=1; info_ok=0; continue
        fi
        d=$(comm -3 <(echo "$info_en_keys") <(keys_of "$f" | sort -u))
        if [ -n "$d" ]; then
            echo "✗ $L.lproj/InfoPlist.strings differs from en:"; echo "$d" | sed 's/^/    /'
            FAIL=1; info_ok=0
        fi
    done
    # A usage description in Info.plist with no entry here is shown in English.
    plist_keys=$(grep -oE '<key>NS[A-Za-z]+UsageDescription</key>' "$plist" \
                 | sed -E 's|</?key>||g' | sort -u)
    uncovered=$(comm -23 <(echo "$plist_keys") <(echo "$info_en_keys"))
    if [ -n "$uncovered" ]; then
        echo "✗ Info.plist usage descriptions with no InfoPlist.strings entry — English everywhere:"
        echo "$uncovered" | sed 's/^/    /'
        FAIL=1; info_ok=0
    fi
    [ "$info_ok" -eq 1 ] && \
        echo "✓ InfoPlist.strings — $(echo "$info_en_keys" | wc -l | tr -d ' ') keys in each locale, every Info.plist prompt covered"
fi

# ── 5. format specifiers survive translation ──────────────────────────────────
#
# Compared by position and conversion type, not as raw text: Japanese reorders
# arguments with %1$d / %2$d on purpose, and that is correct, not a defect.
python3 - "$STRINGS" "${OTHER_LOCALES[@]}" <<'PY' || FAIL=1
import re, sys, io, os
root = sys.argv[1]
SPEC = re.compile(r'%(?:(\d+)\$)?(l{0,2}[du]|[@fs])')
def types(s):
    out, nxt = {}, 1
    for pos, conv in SPEC.findall(s):
        if pos: out[int(pos)] = conv
        else:   out[nxt] = conv; nxt += 1
    return out
def kv(loc):
    p = os.path.join(root, f"{loc}.lproj", "Localizable.strings")
    return dict(re.findall(r'^"([^"]+)"\s*=\s*"(.*)";\s*$', io.open(p, encoding="utf-8").read(), re.M))
en, bad = kv("en"), 0
for loc in sys.argv[2:]:
    for k, v in kv(loc).items():
        if k in en and types(en[k]) != types(v):
            print(f"\u2717 {loc}.lproj/{k} does not match the English format specifiers")
            print(f"    en: {en[k]}")
            print(f"    {loc}: {v}")
            bad += 1
if bad:
    print("  A mismatched specifier is a crash in that locale, not a typo.")
    sys.exit(1)
print("\u2713 format specifiers match English in every locale")
PY

# ── 6. text starts with a capital ─────────────────────────────────────────────
#
# Until 2026-12-28 a quarter of the buttons and titles were left in the lower case of the first,
# terminal-like design: "enable search?" stood over "enable" and "Cancel". What goes on a line of
# its own starts with a capital. Japanese has none. A text that goes on from something before it
# is listed here, with what comes before.
python3 - "$STRINGS" "${CODE_ROOTS[@]}" <<'PY' || FAIL=1
import io, os, re, sys
MID_SENTENCE = {
    "message_selected",         # "1 message selected"
    "messages_selected",        # "3 messages selected"
    "chat_new_below",           # "Scroll to the latest, 3 new below"
    "history_sync_eta_seconds", # "12 MB of 40 MB · about 30 s left"
    "history_sync_eta_minutes", # "12 MB of 40 MB · about 2 min left"
    "device_default_name_ios",  # iPhone
}
START = re.compile(r"(?:>\s*)?([^\W\d_])")
PAIR = re.compile(r'^"([^"]+)"\s*=\s*"(.*)";\s*$', re.M)
def small(value):
    m = START.match(value)
    return bool(m) and m[1].islower() and not re.match(r"\w+://", value)
assert small("enable") and small("> жест") and small("միացնել") and not small("Enable")
assert not small("%d files") and not small("konstruct://add")
root, bad = sys.argv[1], 0
for loc in sorted(d for d in os.listdir(root) if d.endswith(".lproj") and d != "ja.lproj"):
    path = os.path.join(root, loc, "Localizable.strings")
    if not os.path.exists(path): continue
    for key, value in PAIR.findall(io.open(path, encoding="utf-8").read()):
        if key not in MID_SENTENCE and small(value):
            print(f"\u2717 {loc}/{key} starts in lower case: {value}")
            bad += 1
for top in sys.argv[2:]:
    for folder, _, names in os.walk(top):
        for name in names:
            if not name.endswith(".swift"): continue
            path = os.path.join(folder, name)
            for n, line in enumerate(io.open(path, encoding="utf-8"), 1):
                if re.search(r'NSLocalizedString\([^)]*\)\.lowercased\(\)', line):
                    print(f"\u2717 {path}:{n} puts a localized text in lower case")
                    bad += 1
if bad: sys.exit(1)
print("\u2713 every text on a line of its own starts with a capital")
PY

exit $FAIL
