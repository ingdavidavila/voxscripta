#!/bin/bash
# Fails when Strings.swift and the translations have drifted apart.
#
# An untranslated string is invisible at runtime: it falls back to English and
# looks deliberate. The only way to notice is to compare the two files, so that
# comparison belongs in the build rather than in someone's memory.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Every file that can produce a translatable key: the interface table plus
# anything calling String(localized:). Discovered rather than listed, so a new
# call site cannot quietly escape the check.
# Found rather than named: the table moved from VoxScriptaApp to
# VoxScriptaUI when the interface became a library, and a hardcoded path
# failed the app build instead of saying so.
TABLE="$(find "$ROOT/Sources" -name Strings.swift | head -1)"
[ -n "$TABLE" ] || { echo "no Strings.swift under Sources" >&2; exit 1; }
SOURCES=("$TABLE")
while IFS= read -r file; do
    [ "$file" = "${SOURCES[0]}" ] || SOURCES+=("$file")
done < <(grep -rl 'String(localized: "' "$ROOT/Sources" | sort)
STATUS=0

for lproj in "$ROOT"/Resources/Localization/*.lproj; do
    language="$(basename "$lproj" .lproj)"
    strings="$lproj/Localizable.strings"
    [ -f "$strings" ] || continue

    # English is the development language and the keys are English text, so
    # en.lproj is deliberately empty — it exists only so the bundle declares
    # English as a real localization rather than a fallback. Checking it would
    # report every string as missing, which is how this was first noticed.
    if [ "$language" = "en" ]; then
        printf "  %-10s development language, no entries needed\n" "$language"
        continue
    fi

    missing=0
    while IFS=$'\t' read -r name english; do
        [ -n "$english" ] || continue
        # Compare on the key, which is the English text itself.
        if ! grep -Fq "\"$english\" = " "$strings"; then
            printf "  %-10s missing: %s\n" "$language" "$name"
            missing=$((missing + 1))
        fi
    # `tr -d '\r'`: on Windows the interpreter emits CRLF, which makes every
    # English key end in a carriage return and every single string read as
    # missing — the Windows session saw all 302 reported missing and had to
    # wrap python3 by hand to get a true answer. A gate that cries wolf on one
    # platform is a gate that platform learns to skip.
    done < <(python3 "$ROOT/Tools/extract-strings.py" "${SOURCES[@]}" | tr -d '\r')

    total="$(python3 "$ROOT/Tools/extract-strings.py" "${SOURCES[@]}" \
              | tr -d '\r' | wc -l | tr -d ' ')"
    if [ "$missing" -eq 0 ]; then
        printf "  %-10s %s strings, complete\n" "$language" "$total"
    else
        printf "  %-10s %s of %s missing\n" "$language" "$missing" "$total"
        STATUS=1
    fi
done

# Permission prompts live in InfoPlist.strings, which the system reads and
# Strings.swift cannot reach. Same failure mode — an untranslated prompt looks
# deliberate — so the same comparison, against en.lproj as the reference.
REFERENCE="$ROOT/Resources/Localization/en.lproj/InfoPlist.strings"
if [ -f "$REFERENCE" ]; then
    for lproj in "$ROOT"/Resources/Localization/*.lproj; do
        language="$(basename "$lproj" .lproj)"
        [ "$language" = "en" ] && continue
        translated="$lproj/InfoPlist.strings"
        while read -r key; do
            if [ ! -f "$translated" ] || ! grep -Fq "\"$key\" = " "$translated"; then
                printf "  %-10s missing Info.plist prompt: %s\n" "$language" "$key"
                STATUS=1
            fi
        done < <(grep -o '^"[A-Za-z]*" = ' "$REFERENCE" | tr -d '"' | sed 's/ = //')
    done
fi

# ── The Flutter table, which nothing checked ─────────────────────────────────
#
# Everything above inspects Resources/Localization/*.lproj, which is the Apple
# apps and only them. Windows, Linux and Android read a different table
# entirely — flutter/app/lib/l10n/*.arb — and a third thing, the wording of the
# engine's error codes, lives in Dart because the engine cannot translate its
# own sentences off Apple's platforms.
#
# None of those three was checked by anything. That is how `notEntitled` — the
# sentence a reader sees the morning their trial ends — sat unworded while this
# script reported "complete": it was complete, for the half it was looking at.
# This checks the other half.
ARB_EN="$ROOT/flutter/app/lib/l10n/app_en.arb"
ARB_ES="$ROOT/flutter/app/lib/l10n/app_es.arb"
FAILURE_TEXT="$ROOT/flutter/app/lib/src/failure_text.dart"

if [ -f "$ARB_EN" ] && [ -f "$ARB_ES" ]; then
    # Python rather than grep: an .arb is JSON, `@key` entries are metadata
    # rather than strings, and a grep that counted lines starting with a quote
    # reported 461 English against 282 Spanish — 179 phantom missing strings.
    # Parsing says 282 and 282.
    if ! python3 - "$ARB_EN" "$ARB_ES" "$FAILURE_TEXT" <<'PYGATE'
import json, re, sys

en_path, es_path, dart_path = sys.argv[1], sys.argv[2], sys.argv[3]
status = 0

en = json.load(open(en_path))
es = json.load(open(es_path))
keys = lambda d: {k for k in d if not k.startswith("@")}
en_k, es_k = keys(en), keys(es)

missing = sorted(en_k - es_k)
stale = sorted(es_k - en_k)
if missing:
    print(f"  flutter    {len(missing)} of {len(en_k)} missing: {', '.join(missing[:8])}"
          + (" …" if len(missing) > 8 else ""))
    status = 1
if stale:
    print(f"  flutter    {len(stale)} translated keys no longer exist: "
          + ", ".join(stale[:8]))
    status = 1

# A placeholder dropped in translation is worse than a missing string: the
# sentence renders, with the file name or the number simply gone.
bad = []
for k in sorted(en_k & es_k):
    if set(re.findall(r"\{(\w+)\}", en[k])) != set(re.findall(r"\{(\w+)\}", es[k])):
        bad.append(k)
if bad:
    print(f"  flutter    placeholders differ in: {', '.join(bad[:8])}")
    status = 1

if not (missing or stale or bad):
    print(f"  flutter    {len(en_k)} strings, complete")

# Every error the engine can raise must have words in Dart, or the reader gets
# the engine's English sentence. invalidArgument is deliberately excluded: it
# means the interface handed the engine something it refuses, which is a bug to
# fix rather than a sentence to translate.
EXEMPT = {"invalidArgument"}
codes = set()
for line in open(f"{en_path.rsplit('/flutter/', 1)[0]}/Sources/VoxScriptaCore/Diagnostics/ErrorCode.swift"):
    m = re.search(r'case \.(\w+): "(\w+)"', line)
    if m:
        codes.add(m.group(2))
dart = open(dart_path).read()
worded = set(re.findall(r"'(\w+)' (?:when|=>)", dart))
unworded = sorted(codes - worded - EXEMPT)
if unworded:
    print(f"  flutter    error codes with no Spanish wording: {', '.join(unworded)}")
    status = 1
elif codes:
    print(f"  flutter    {len(codes - EXEMPT)} error codes, all worded")

sys.exit(status)
PYGATE
    then
        STATUS=1
    fi
fi

exit $STATUS
