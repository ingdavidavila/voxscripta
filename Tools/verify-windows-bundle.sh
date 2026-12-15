#!/bin/bash
# Checks a Windows release bundle before anyone is handed it.
#
# The build itself only warns when something is missing: CMake prints a warning
# for an absent engine or polish model and carries on, and the result starts,
# looks fine, and fails on somebody else's PC. This is the check the Linux
# package already makes (Tools/package-linux.sh), for the same reason.
#
#   Tools/verify-windows-bundle.sh [bundle-folder]
#
# Run by hand: CI has no Windows runner and names only Tools/check-*.sh, so
# nothing runs this unless a person does.
#
# The default folder is the one `flutter build windows --release` writes.
# Exits non-zero, naming every problem, so it can sit in front of any copy,
# zip or installer step.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE="${1:-$ROOT/flutter/app/build/windows/x64/runner/Release}"
MINGW_BIN="${VOXSCRIPTA_MINGW_BIN:-/c/msys64/ucrt64/bin}"
NAMES="$ROOT/Tools/model-names.txt"

problems=0
problem() { echo "  $1" >&2; problems=$((problems + 1)); }

[ -d "$BUNDLE" ] || { echo "no bundle at $BUNDLE; run flutter build windows --release" >&2; exit 1; }
[ -x "$MINGW_BIN/objdump.exe" ] || { echo "no objdump in $MINGW_BIN; set VOXSCRIPTA_MINGW_BIN" >&2; exit 1; }
[ -f "$NAMES" ] || { echo "no $NAMES" >&2; exit 1; }

# The model names come from the same pin the engines are held to.
name_of() { grep -E "^$1 " "$NAMES" | tr -d '\r' | cut -d' ' -f2; }
POLISH="$(name_of polish)"
WHISPER_PREFERRED="$(name_of preferredWhisper)"
WHISPER_FALLBACK="$(name_of fallbackWhisper)"
[ -n "$POLISH" ] && [ -n "$WHISPER_PREFERRED" ] && [ -n "$WHISPER_FALLBACK" ] \
    || { echo "$NAMES does not pin all three model names" >&2; exit 1; }

# What the app cannot start or run without.
for file in voxscripta.exe VoxScriptaFFI.dll flutter_windows.dll \
        data/app.so data/icudtl.dat data/flutter_assets/NOTICES.Z \
        libwinpthread-1.dll zlib1.dll "models/$POLISH"; do
    [ -f "$BUNDLE/$file" ] || problem "missing $file"
done
if [ ! -f "$BUNDLE/models/$WHISPER_PREFERRED" ] && [ ! -f "$BUNDLE/models/$WHISPER_FALLBACK" ]; then
    problem "no speech model: neither models/$WHISPER_PREFERRED nor models/$WHISPER_FALLBACK"
fi

# A debug engine contains the variable that fakes a subscription.
for engine in "$BUNDLE"/VoxScriptaFFI*.dll; do
    [ -f "$engine" ] || continue
    if grep -aqF VOXSCRIPTA_ENTITLEMENT "$engine"; then
        problem "$(basename "$engine") is a debug build; it can fake a subscription"
    fi
done

# Every import must be beside the program or part of Windows. PATH is left out
# on purpose: it is what hides a missing library on the PC that built it.
SYSTEM32="$(cygpath -u "$SYSTEMROOT")/System32"
for file in "$BUNDLE"/*.dll "$BUNDLE"/voxscripta.exe; do
    [ -f "$file" ] || continue
    for import in $("$MINGW_BIN/objdump.exe" -p "$file" 2>/dev/null | tr -d '\r' | sed -n 's/.*DLL Name: //p'); do
        case "$import" in api-ms-*|ext-ms-*) continue ;; esac
        if [ ! -f "$BUNDLE/$import" ] && [ ! -f "$SYSTEM32/$import" ]; then
            problem "$(basename "$file") needs $import, which is neither in the bundle nor part of Windows"
        fi
    done
done

if [ "$problems" -ne 0 ]; then
    echo "verify-windows-bundle: $problems problem(s) in $BUNDLE" >&2
    exit 1
fi
echo "verify-windows-bundle: ok ($(ls "$BUNDLE" | wc -l) entries, engine, models and every import present)"
