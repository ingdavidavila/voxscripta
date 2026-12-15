#!/bin/bash
# Turns a Linux release bundle into an installable .deb in build/linux-package/.
#
# Run on the oldest Linux the package should start on (Ubuntu 22.04), after:
#   Tools/stage-linux.sh
#   (cd flutter/app && flutter build linux --release)
#
# The bundle is checked before anything is written, because a package that
# installs and then cannot load its engine looks fine until somebody else runs
# it. Every shared library a binary asks for must be in the bundle or named in
# SYSTEM_LIBS below, and the package's dependencies are generated from that same
# table, so the two cannot drift apart.
#
#   VOXSCRIPTA_BUNDLE      the bundle to package
#   VOXSCRIPTA_MAINTAINER  "Name <address>" for the package
#   VOXSCRIPTA_SWIFT_LICENSE  the toolchain's LICENSE.txt
#   VOXSCRIPTA_CHECK_ONLY  set to 1 to check the bundle and stop
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE="${VOXSCRIPTA_BUNDLE:-$ROOT/flutter/app/build/linux/x64/release/bundle}"
OUT="$ROOT/build/linux-package"
APP_ID="$(grep -E '^appId ' "$ROOT/Tools/app-identity.txt" | tr -d '\r' | cut -d' ' -f2)"
[ -n "$APP_ID" ] || { echo "package-linux: no appId in Tools/app-identity.txt" >&2; exit 1; }
MAINTAINER="${VOXSCRIPTA_MAINTAINER:-Vox Scripta maintainers}"
MAX_GLIBC="2.35"
NAMES="$ROOT/Tools/model-names.txt"

fail() { echo "package-linux: $*" >&2; exit 1; }

for tool in readelf dpkg-deb dpkg; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done

# The model names come from the pin the engines are held to, not from a copy.
name_of() { grep -E "^$1 " "$NAMES" | tr -d '\r' | cut -d' ' -f2; }
POLISH="$(name_of polish)"
WHISPER_PREFERRED="$(name_of preferredWhisper)"
WHISPER_FALLBACK="$(name_of fallbackWhisper)"
[ -n "$POLISH" ] && [ -n "$WHISPER_PREFERRED" ] && [ -n "$WHISPER_FALLBACK" ] \
    || fail "$NAMES does not pin all three model names"

# What the system provides, and the package that provides it.
declare -A SYSTEM_LIBS=(
    [ld-linux-x86-64.so.2]=libc6 [libc.so.6]=libc6 [libm.so.6]=libc6
    [libdl.so.2]=libc6 [libpthread.so.0]=libc6 [librt.so.1]=libc6
    [libgcc_s.so.1]=libgcc-s1 [libstdc++.so.6]=libstdc++6
    [libgomp.so.1]=libgomp1 [libz.so.1]=zlib1g [libbz2.so.1.0]=libbz2-1.0
    [libgtk-3.so.0]=libgtk-3-0 [libgdk-3.so.0]=libgtk-3-0
    [libglib-2.0.so.0]=libglib2.0-0 [libgobject-2.0.so.0]=libglib2.0-0
    [libgio-2.0.so.0]=libglib2.0-0 [libatk-1.0.so.0]=libatk1.0-0
    [libcairo.so.2]=libcairo2 [libcairo-gobject.so.2]=libcairo-gobject2
    [libpango-1.0.so.0]=libpango-1.0-0
    [libpangocairo-1.0.so.0]=libpangocairo-1.0-0
    [libharfbuzz.so.0]=libharfbuzz0b [libgdk_pixbuf-2.0.so.0]=libgdk-pixbuf-2.0-0
    [libfontconfig.so.1]=libfontconfig1 [libepoxy.so.0]=libepoxy0
)

# Loaded or run by name while the app is running, so no binary lists them:
# the file dialogs, "open folder", the microphone and OpenGL. The first of each
# pair of alternatives that exists is what apt installs.
RUNTIME_DEPENDS=(
    "zenity | kdialog"
    "xdg-utils"
    "libasound2t64 | libasound2"
    "libpulse0"
    "libgl1"
    "libegl1"
)

# ── Check the bundle ─────────────────────────────────────────────────────────
[ -d "$BUNDLE" ] || fail "no bundle at $BUNDLE; run flutter build linux --release"
for file in voxscripta lib/libVoxScriptaFFI.so lib/libapp.so \
        lib/libflutter_linux_gtk.so data/icudtl.dat "models/$POLISH" \
        data/icons/icon-256.png data/flutter_assets/NOTICES.Z; do
    [ -f "$BUNDLE/$file" ] || fail "the bundle has no $file"
done
[ -f "$BUNDLE/models/$WHISPER_PREFERRED" ] || [ -f "$BUNDLE/models/$WHISPER_FALLBACK" ] \
    || fail "the bundle has no speech model: neither models/$WHISPER_PREFERRED nor models/$WHISPER_FALLBACK"

if grep -aqF VOXSCRIPTA_ENTITLEMENT "$BUNDLE/lib/libVoxScriptaFFI.so"; then
    fail "the engine is a debug build; it can fake a subscription"
fi

declare -A needed_packages=()
problems=0
glibc="2.0"
for file in "$BUNDLE/voxscripta" "$BUNDLE"/lib/*.so*; do
    name="${file#"$BUNDLE"/}"
    dynamic="$(readelf -d "$file" 2>/dev/null)" || fail "$name is not a library or program"
    while read -r lib; do
        [ -n "$lib" ] || continue
        [ -e "$BUNDLE/lib/$lib" ] && continue
        if [ -n "${SYSTEM_LIBS[$lib]:-}" ]; then
            needed_packages["${SYSTEM_LIBS[$lib]}"]=1
        else
            echo "  $name needs $lib, which is neither bundled nor a known system library" >&2
            problems=$((problems + 1))
        fi
    done < <(sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' <<<"$dynamic")
    # A search path into the build machine works there and nowhere else.
    while read -r entry; do
        case "$entry" in
            ''|'$ORIGIN'|'$ORIGIN/'*) ;;
            *) echo "  $name searches $entry" >&2; problems=$((problems + 1)) ;;
        esac
    done < <(sed -n 's/.*(R\(UN\)\{0,1\}PATH).*\[\(.*\)\]/\2/p' <<<"$dynamic" | tr ':' '\n')
    wanted="$(readelf -V "$file" 2>/dev/null | grep -oE 'GLIBC_[0-9]+\.[0-9]+' | cut -d_ -f2 | sort -V | tail -1 || true)"
    glibc="$(printf '%s\n%s\n' "$glibc" "${wanted:-2.0}" | sort -V | tail -1)"
done
[ "$problems" -eq 0 ] || fail "$problems problem(s) in the bundle; nothing was packaged"
[ "$(printf '%s\n%s\n' "$glibc" "$MAX_GLIBC" | sort -V | tail -1)" = "$MAX_GLIBC" ] \
    || fail "the bundle needs glibc $glibc, newer than $MAX_GLIBC; build on Ubuntu 22.04"
echo "bundle checked: needs glibc $glibc"
[ "${VOXSCRIPTA_CHECK_ONLY:-}" = "1" ] && exit 0

# ── Licences ─────────────────────────────────────────────────────────────────
# The package redistributes other people's work; it does not go out without
# their terms beside it.
SWIFT_LICENSE="${VOXSCRIPTA_SWIFT_LICENSE:-}"
if [ -z "$SWIFT_LICENSE" ] && command -v swift >/dev/null 2>&1; then
    SWIFT_LICENSE="$(dirname "$(readlink -f "$(command -v swift)")")/../share/swift/LICENSE.txt"
fi
declare -A LICENSES=(
    [ffmpeg-LGPL-2.1.txt]="$ROOT/vendor/ffmpeg/COPYING.LGPLv2.1"
    [ffmpeg-LICENSE.md]="$ROOT/vendor/ffmpeg/LICENSE.md"
    [llama.cpp.txt]="$ROOT/vendor/llama.cpp/LICENSE"
    [whisper.cpp.txt]="$ROOT/vendor/whisper.cpp/LICENSE"
    [miniaudio.txt]="$ROOT/vendor/miniaudio/LICENSE"
    [swift.txt]="$SWIFT_LICENSE"
)
for name in "${!LICENSES[@]}"; do
    [ -f "${LICENSES[$name]}" ] || fail "no licence text for $name (${LICENSES[$name]:-unset})"
done

# ── Build the package ────────────────────────────────────────────────────────
VERSION="$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.+~]*\).*/\1/p' "$ROOT/flutter/app/pubspec.yaml")"
[ -n "$VERSION" ] || fail "no version in flutter/app/pubspec.yaml"
ARCH="$(dpkg --print-architecture)"
STAGE="$OUT/root"
DOC="$STAGE/usr/share/doc/voxscripta"
rm -rf "$OUT"
mkdir -p "$STAGE/DEBIAN" "$STAGE/opt/voxscripta" "$STAGE/usr/bin" \
    "$STAGE/usr/share/applications" "$DOC/licenses"

cp -R "$BUNDLE/." "$STAGE/opt/voxscripta/"

# A script, not a link: the engine looks for its models beside the path the
# program was started with, so that path has to be the real one.
cat > "$STAGE/usr/bin/voxscripta" <<'LAUNCHER'
#!/bin/sh
exec /opt/voxscripta/voxscripta "$@"
LAUNCHER

cp "$ROOT/flutter/app/linux/packaging/$APP_ID.desktop" "$STAGE/usr/share/applications/"
for size in 16 32 48 64 128 256 512; do
    icon="$BUNDLE/data/icons/icon-$size.png"
    [ -f "$icon" ] || continue
    dir="$STAGE/usr/share/icons/hicolor/${size}x${size}/apps"
    mkdir -p "$dir"
    cp "$icon" "$dir/$APP_ID.png"
done

for name in "${!LICENSES[@]}"; do cp "${LICENSES[$name]}" "$DOC/licenses/$name"; done
ffmpeg_commit="$(git -C "$ROOT/vendor/ffmpeg" rev-parse HEAD 2>/dev/null || true)"
cat > "$DOC/copyright" <<NOTICE
Vox Scripta is distributed with the following third-party components. Their
terms are in the licenses/ directory beside this file unless stated otherwise.

FFmpeg (LGPL 2.1)
  Built with --disable-gpl --disable-nonfree --disable-version3 and shipped as
  shared libraries in /opt/voxscripta/lib, where they can be replaced.
  Source: https://ffmpeg.org/${ffmpeg_commit:+ at commit $ffmpeg_commit}
llama.cpp, whisper.cpp (MIT), miniaudio (see its licence)
Swift runtime and Foundation libraries, LLVM C++ runtime (see swift.txt)
Flutter and Dart packages
  /opt/voxscripta/data/flutter_assets/NOTICES.Z
Whisper speech model by OpenAI (MIT)
Qwen2.5-1.5B-Instruct language model by the Qwen team
  Apache License 2.0, /usr/share/common-licenses/Apache-2.0
NOTICE

# Readable by everyone, writable by nobody but root, whatever the umask was.
chmod -R u=rwX,go=rX "$STAGE"
chmod 755 "$STAGE/usr/bin/voxscripta" "$STAGE/opt/voxscripta/voxscripta"

depends=()
for package in "${!needed_packages[@]}"; do
    [ "$package" = "libc6" ] && package="libc6 (>= $glibc)"
    depends+=("$package")
done
depends+=("${RUNTIME_DEPENDS[@]}")
joined="$(printf '%s\n' "${depends[@]}" | sort -u | paste -sd, - | sed 's/,/, /g')"

cat > "$STAGE/DEBIAN/control" <<CONTROL
Package: voxscripta
Version: $VERSION
Section: sound
Priority: optional
Architecture: $ARCH
Maintainer: $MAINTAINER
Installed-Size: $(du -sk --exclude=DEBIAN "$STAGE" | cut -f1)
Depends: $joined
Description: Transcribe audio on this computer
 Vox Scripta records or opens audio and writes it out as text, on this
 computer. The speech and language models are included.
CONTROL

# The models are nearly all of the size and barely compress, so compressing
# hard costs minutes and saves little.
DEB="$OUT/voxscripta_${VERSION}_${ARCH}.deb"
dpkg-deb --root-owner-group -Zgzip -z1 --build "$STAGE" "$DEB" >/dev/null
rm -rf "$STAGE"
echo "packaged $DEB ($(du -h "$DEB" | cut -f1))"
