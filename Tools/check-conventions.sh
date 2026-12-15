#!/bin/bash
# Checks the few conventions a script can actually check.
#
# Docs/CONVENTIONS.md has sixteen rules. Most are judgements a program cannot
# make: whether a default fails closed, whether a fixture resembles real input,
# whether a stopgap was deleted. Pretending otherwise would be rule 13's third
# face — a check judged by eye, dressed up as automation.
#
# What a script *can* check is whether the other checks are wired to anything.
# That is the failure that cost the most here: check-localization.sh existed,
# worked, and was invoked by nothing, so it failed locally for three weeks while
# the macOS release bundle could not be built and nobody knew. This is the gate
# that watches the gates.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
status=0

fail() { echo "  FAIL  $1" >&2; status=1; }
pass() { printf "  ok    %s\n" "$1"; }

# ── Rule 12, the unwired face ────────────────────────────────────────────────
# Every gate in Tools/ that exists to be run by CI must be named by CI. A new
# check-*.sh that nothing invokes is the exact shape of the three-week failure.
WORKFLOW=".github/workflows/ci.yml"
if [ ! -f "$WORKFLOW" ]; then
    fail "no $WORKFLOW — the gates have nowhere to run"
else
    # Discovered, not listed. This loop named three gates by hand, directly
    # under a comment saying "a new check-*.sh that nothing invokes is the exact
    # shape of the three-week failure" — so it could not see the one thing it
    # exists to see. check-release-binary.sh was written, proved, and left
    # unwired and uncommitted, and this said "Conventions ok".
    # Tracked gates only, not whatever is lying in Tools/.
    #
    # Globbing the working directory looked equivalent and is not: a gate
    # written but deliberately held back — because it fails until a fix lands,
    # which is exactly when you would hold one — is untracked, invisible to CI
    # by definition, and was failing this check for existing. That turned a
    # correct decision to wait into a red local chain, which is the kind of
    # false positive that gets a gate switched off.
    for path in $(git ls-files 'Tools/check-*.sh' 2>/dev/null); do
        gate="$(basename "$path")"
        if grep -q "$gate" "$WORKFLOW"; then
            pass "$gate is wired into CI"
        else
            fail "Tools/$gate exists and CI never runs it (CONVENTIONS rule 13)"
        fi
    done
fi

# ── Rule 12, the pipe face ───────────────────────────────────────────────────
# A gate whose output goes through a pipe reports the pipe's exit status. Both
# sessions got this wrong, once into a git push with findings on screen. The
# repository's own scripts have never done it; this keeps it that way.
piped="$(grep -rnE '(check-[a-z-]+\.sh|test\.sh|flutter analyze|swift build)[^|&]*\|[[:space:]]*(tail|head|grep)' \
          Tools/ "$WORKFLOW" 2>/dev/null | grep -v 'check-conventions.sh' || true)"
if [ -n "$piped" ]; then
    echo "$piped" >&2
    fail "a gate is judged through a pipe (CONVENTIONS rule 13)"
else
    pass "no gate is judged through a pipe"
fi

# ── Rule 1, as far as a script can reach ─────────────────────────────────────
# The conventions only bind anyone if they are loaded. CLAUDE.md is what every
# session reads without being asked; if it stops naming the conventions, the
# rules are a document nobody opens — which is rule 1 applied to rule 1.
if [ ! -f CLAUDE.md ]; then
    fail "no CLAUDE.md — nothing loads the conventions automatically"
elif ! grep -q "CONVENTIONS.md" CLAUDE.md; then
    fail "CLAUDE.md does not point at Docs/CONVENTIONS.md (CONVENTIONS rule 1)"
else
    pass "CLAUDE.md points at the conventions"
fi

# ── Rule 14 ──────────────────────────────────────────────────────────────────
# The ABI symbol count lives in check-abi.sh, where it is compared. A second
# copy in prose rotted twice: bindings.dart said "thirty-three symbols" when it
# was 38, and it is 41 now.
counted="$(grep -oE 'all [0-9]+ symbols' Tools/check-abi.sh | grep -oE '[0-9]+' | head -1 || true)"
if [ -z "$counted" ]; then
    fail "check-abi.sh no longer states a symbol count for this check to compare"
else
    stale="$(grep -rniE '\b(thirty|forty|fifty)[a-z-]*[[:space:]]+symbols|\b[0-9]+ symbols' \
              ffi/ flutter/voxscripta_engine/lib/ Sources/VoxScriptaFFI/ 2>/dev/null \
              | grep -viE "$counted symbols" || true)"
    if [ -n "$stale" ]; then
        echo "$stale" >&2
        fail "a symbol count is written in prose and disagrees with check-abi.sh ($counted)"
    else
        pass "no stale symbol count in prose"
    fi
fi

# Every "rule N" this repository cites has to land on a rule that exists.
#
# This script cited rule 12 twice for clauses belonging to rule 13, because the
# rule it meant had been renumbered under it. Rule 15 says numbers in prose rot
# and belong where they are compared — so here is where they are compared. The
# document's rule numbers are now stable names rather than positions, which is
# what makes this check possible at all.
cited="$(grep -rhoE 'rule [0-9]+' Tools/ Sources/ Docs/CONVENTIONS.md 2>/dev/null \
          | grep -oE '[0-9]+' | sort -un || true)"
missing=""
for n in $cited; do
    grep -qE "^### $n\. " Docs/CONVENTIONS.md || missing="$missing $n"
done
if [ -n "$missing" ]; then
    fail "cited CONVENTIONS rules that do not exist:$missing"
else
    pass "every cited rule number exists"
fi

# The ABI version is pinned in four places and nothing proved they agree.
#
# Bumping it to 13 left the Swift test asserting 12 and the check-abi.sh C
# assertion asserting 12, while its own success message had already been
# changed to say 13 — prose and assertion disagreeing inside one file. The test
# caught one of those. Nothing would have caught the combination that matters
# most: an engine at 13 with the Dart package still at 12, which ships an app
# that refuses to load its own engine.
engine_abi="$(grep -oE 'private let abiVersion: Int32 = [0-9]+' \
               Sources/VoxScriptaFFI/VoxScriptaFFI.swift | grep -oE '[0-9]+$' || true)"
dart_abi="$(grep -oE 'supportedAbiVersion = [0-9]+' \
             flutter/voxscripta_engine/lib/src/engine.dart | grep -oE '[0-9]+$' || true)"
c_abi="$(grep -oE 'vs_abi_version\(\) == [0-9]+' Tools/check-abi.sh \
          | grep -oE '[0-9]+$' || true)"
test_abi="$(grep -oE 'vs_abi_version\(\) == [0-9]+' \
             Tests/VoxScriptaFFITests/FFISurfaceTests.swift | grep -oE '[0-9]+$' || true)"
# The fifth pin is a file rather than a line of source, so that a build system
# with no Swift parser can read it. The Android side needs that: after a bump,
# staged jniLibs are silently the old ABI and the app only says so at launch —
# a release bundle built happily around one. Checked here rather than written
# here, because a gate with a side effect dirties the tree it is run in.
file_abi="$(tr -d '[:space:]' < Tools/abi-version.txt 2>/dev/null || true)"
if [ -z "$engine_abi" ]; then
    fail "cannot find the engine's abiVersion for this check to compare"
elif [ "$dart_abi" = "$engine_abi" ] && [ "$c_abi" = "$engine_abi" ] \
     && [ "$test_abi" = "$engine_abi" ] && [ "$file_abi" = "$engine_abi" ]; then
    pass "all five ABI pins agree ($engine_abi)"
else
    echo "  engine $engine_abi / dart $dart_abi / check-abi $c_abi" >&2
    echo "  test $test_abi / Tools/abi-version.txt $file_abi" >&2
    fail "the ABI version is pinned in five places and they disagree"
fi

# ── Rule 22's one mechanizable half ──────────────────────────────────────────
# The desktop open and save dialogs hand the user's own file name to zenity,
# kdialog, osascript and powershell. On Linux that name is an ordinary argv
# element and is safe for exactly one reason: `Process.run` without
# `runInShell` execs the program directly, so nothing parses it. A single
# `runInShell: true` anywhere would turn every one of those names into code —
# and a file called `evil"; rm -rf ~; ".txt` is a file anyone can create.
#
# The name travels in the environment on macOS and Windows because those two
# are handed a *script*, not because argv is dangerous. Nothing stated the
# difference, so a test asserted the script rule on Linux too and sat red on CI
# for days. The rule is in Docs/CONVENTIONS.md; this is the half a script can
# hold.
# Binary files are skipped (-I): a built flutter_windows.dll contains this string.
# Matched as a named argument, not as a word: the comment in file_saver_test
# explaining why the shell is absent must not be the thing that trips this.
shelled="$(grep -rInE 'runInShell[[:space:]]*:' flutter/ 2>/dev/null \
            | grep -v '/\.dart_tool/' | grep -v '/build/' \
            | grep -vE ':[[:space:]]*(//|\*|/\*)' || true)"
if [ -n "$shelled" ]; then
    echo "$shelled" >&2
    fail "a command is run through a shell; dialog arguments carry file names (CONVENTIONS rule 22)"
else
    pass "no desktop command is run through a shell"
fi

# ── Rule 23: no unbounded wait on a semaphore ────────────────────────────────
# `DispatchSemaphore.wait()` with no timeout blocks the calling thread forever
# if the thing it waits for never arrives. When that thread belongs to Swift's
# cooperative pool — every test body does, and the pool is only as wide as the
# core count — and the thing it waits for is a `Task`, the wait is holding the
# thread the task needs and can never end.
#
# That is not hypothetical: it cost a 31-minute CI job that printed nothing and
# named no test, on a three-core runner, while passing on every ten-core Mac.
# A bounded wait can report; an unbounded one can only hang. So every wait here
# carries a timeout, and that is a thing a script can check.
#
# `await …wait()` is excluded: that is an async suspension, which hands the
# thread back rather than keeping it. Doc comments are excluded so that the
# explanation of this very rule does not trip it.
unbounded="$(grep -rnE '\.wait\(\)' Sources Tests --include='*.swift' 2>/dev/null \
             | grep -v 'await' \
             | grep -vE ':[[:space:]]*(///|//|\*|/\*)' || true)"
if [ -n "$unbounded" ]; then
    echo "$unbounded" >&2
    fail "a semaphore is waited on with no timeout; give it one and report it (CONVENTIONS rule 23)"
else
    pass "every semaphore wait has a timeout"
fi

# ── Model filenames, pinned across two languages ─────────────────────────────
# The Swift engines decide which model file to OPEN; Android's ModelStore.kt
# decides which to DOWNLOAD and where to put it. Neither can see the other, and
# for a while they agreed only by coincidence — `ggml-small.bin`, `ggml-base.bin`
# and `polish.gguf` were each written out twice, in two languages.
#
# Renaming a model on one side only is the failure worth gating. It is not a
# build error and not a crash: the file is simply not where the engine looks, so
# the device reports "no bundled model" and runs without POLISH. Silent loss of
# a headline feature is the bug `ModelSearch` already exists because of.
#
# So Swift's ModelNames.swift, Kotlin's ModelStore.kt and Tools/model-names.txt
# are held to each other here, the same way the five ABI pins are.
NAMES_FILE="Tools/model-names.txt"
SWIFT_NAMES="Sources/VoxScriptaCore/Models/ModelNames.swift"
KOTLIN_NAMES="flutter/app/android/app/src/main/kotlin/dev/voxscripta/voxscripta/ModelStore.kt"

names_ok=1
for path in "$NAMES_FILE" "$SWIFT_NAMES" "$KOTLIN_NAMES"; do
    [ -f "$path" ] || { fail "model names: $path is missing"; names_ok=0; }
done

if [ "$names_ok" -eq 1 ]; then
    # Read the pin file: "<key> <filename>", comments and blank lines skipped.
    pinned="$(grep -vE '^[[:space:]]*(#|$)' "$NAMES_FILE" | tr -d '\r')"
    [ -n "$pinned" ] || { fail "model names: $NAMES_FILE pins nothing"; names_ok=0; }
fi

if [ "$names_ok" -eq 1 ]; then
    # Keys the two languages spell differently, so the comparison is by
    # meaning rather than by identifier.
    while read -r key file; do
        [ -n "$key" ] || continue
        case "$key" in
            preferredWhisper) kotlin_key="PREFERRED_WHISPER" ;;
            fallbackWhisper)  kotlin_key="FALLBACK_WHISPER" ;;
            polish)           kotlin_key="POLISH" ;;
            *) fail "model names: $NAMES_FILE pins '$key', which no language maps"
               names_ok=0; continue ;;
        esac

        # Matched as an assignment of a literal, so that a doc comment quoting
        # the name is not mistaken for the declaration.
        swift_value="$(grep -oE "let ${key}[[:space:]]*=[[:space:]]*\"[^\"]+\"" \
                       "$SWIFT_NAMES" 2>/dev/null \
                       | head -1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
        kotlin_value="$(grep -oE "val ${kotlin_key}[[:space:]]*=[[:space:]]*\"[^\"]+\"" \
                        "$KOTLIN_NAMES" 2>/dev/null \
                        | head -1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"

        if [ "$swift_value" != "$file" ] || [ "$kotlin_value" != "$file" ]; then
            echo "  $key: pin '$file' / Swift '$swift_value' / Kotlin '$kotlin_value'" >&2
            fail "model name '$key' is pinned in three places and they disagree"
            names_ok=0
        fi
    done <<< "$pinned"
fi

if [ "$names_ok" -eq 1 ]; then
    # And nobody may reintroduce a bare literal beside the constants. Only the
    # two files above may spell a model name; everywhere else asks them.
    # Comments are allowed to name a model — WhisperEngine's measurements do —
    # so only code lines are matched.
    loose="$(grep -rnE '"(ggml-(small|base)\.bin|polish\.gguf)"' Sources \
             --include='*.swift' 2>/dev/null \
             | grep -v "^$SWIFT_NAMES:" \
             | grep -vE ':[[:space:]]*(///|//|\*|/\*)' || true)"
    if [ -n "$loose" ]; then
        echo "$loose" >&2
        fail "a model filename is spelled out in code; ask ModelNames instead"
    else
        pass "all three model-name pins agree, and nothing spells one by hand"
    fi
fi

# ── The product version, pinned across four hand-written places ──────────────
# Four files state the version a user can see, and nothing used to compare
# them. Three said 0.3.0 and one said 1.0.0:
#
#   Sources/VoxScriptaCore/VoxScripta.swift  the engine's own constant, which
#                                            lands in every transcript's
#                                            provenance and heads the
#                                            diagnostics report a user sends us
#   flutter/app/pubspec.yaml                 the Linux .deb's Version, Android's
#                                            versionName, Windows' product
#                                            version
#   flutter/voxscripta_engine/pubspec.yaml   the Dart binding package
#   ios/VoxScripta.xcodeproj/project.pbxproj MARKETING_VERSION, twice, once per
#                                            build configuration
#
# So a user installed "1.0.0" on Linux and sent back a report headed "0.3.0".
# That is not cosmetic: the version in a report is how a bug gets matched to a
# build, and two numbers for one build makes every such report ambiguous.
#
# The macOS bundle was already safe — make-app-bundle.sh parses the Swift
# constant rather than repeating it — which is why only macOS agreed.
#
# Build metadata is deliberately ignored. Flutter writes `1.0.0+1`, where `+1`
# is the build number and is expected to move on its own; only the
# MAJOR.MINOR.PATCH before it has to match.
swift_v="$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' \
           Sources/VoxScriptaCore/VoxScripta.swift 2>/dev/null | head -1)"
app_v="$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.]*\).*/\1/p' \
         flutter/app/pubspec.yaml 2>/dev/null | head -1)"
engine_v="$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.]*\).*/\1/p' \
            flutter/voxscripta_engine/pubspec.yaml 2>/dev/null | head -1)"
ios_vs="$(sed -n 's/.*MARKETING_VERSION = \([^;]*\);.*/\1/p' \
          ios/VoxScripta.xcodeproj/project.pbxproj 2>/dev/null \
          | tr -d ' \t' | sort -u)"
ios_count="$(grep -c 'MARKETING_VERSION' ios/VoxScripta.xcodeproj/project.pbxproj 2>/dev/null || echo 0)"

if [ -z "$swift_v" ]; then
    fail "cannot read VoxScripta.version for the version check"
elif [ "$ios_count" -lt 2 ]; then
    # Both build configurations carry one. If a configuration loses its
    # MARKETING_VERSION, Xcode falls back and the shipped number stops being
    # this file's business without anything saying so.
    fail "ios project has $ios_count MARKETING_VERSION entries; expected one per configuration"
elif [ "$(printf '%s' "$ios_vs" | wc -l)" -gt 0 ]; then
    echo "  ios MARKETING_VERSION disagrees with itself: $(echo $ios_vs)" >&2
    fail "the iOS build configurations state different versions"
elif [ "$app_v" = "$swift_v" ] && [ "$engine_v" = "$swift_v" ] \
     && [ "$ios_vs" = "$swift_v" ]; then
    pass "all four product-version pins agree ($swift_v)"
else
    echo "  swift $swift_v / app $app_v / engine $engine_v / ios $ios_vs" >&2
    fail "the product version is stated in four places and they disagree"
fi

# ── App identity and method-channel names ────────────────────────────────────
# The application id is spelled by Android, Linux, macOS and the desktop file;
# four method channels are spelled once in Dart and once in Kotlin. Tools/
# app-identity.txt pins them, so a rename in one place fails here instead of at
# run time on a phone.
IDENTITY="Tools/app-identity.txt"
APP_DIR="flutter/app"
KOTLIN="$APP_DIR/android/app/src/main/kotlin/dev/voxscripta/voxscripta/MainActivity.kt"
identity_ok=1
if [ ! -f "$IDENTITY" ]; then
    fail "app identity: $IDENTITY is missing"; identity_ok=0
else
    pinned_id="$(grep -E '^appId ' "$IDENTITY" | tr -d '\r' | cut -d' ' -f2)"
    [ -n "$pinned_id" ] || { fail "app identity: $IDENTITY pins no appId"; identity_ok=0; }
fi

if [ "$identity_ok" -eq 1 ]; then
    expect_id() {  # <where> <found>
        if [ "$2" != "$pinned_id" ]; then
            echo "  app identity: $1 says '$2', pin says '$pinned_id'" >&2; identity_ok=0
        fi
    }
    one() { grep -hoE "$1" "$2" 2>/dev/null | head -1 | tr -d '\r' | sed -E "$3" || true; }
    gradle="$APP_DIR/android/app/build.gradle.kts"
    expect_id "android applicationId" "$(one 'applicationId = "[^"]+"' "$gradle" 's/.*"([^"]+)".*/\1/')"
    expect_id "android namespace" "$(one 'namespace = "[^"]+"' "$gradle" 's/.*"([^"]+)".*/\1/')"
    expect_id "linux APPLICATION_ID" \
        "$(one 'set\(APPLICATION_ID "[^"]+"' "$APP_DIR/linux/CMakeLists.txt" 's/.*"([^"]+)".*/\1/')"
    expect_id "macos PRODUCT_BUNDLE_IDENTIFIER" \
        "$(one 'PRODUCT_BUNDLE_IDENTIFIER = [^ ]+' "$APP_DIR/macos/Runner/Configs/AppInfo.xcconfig" 's/.*= //')"
    desktop="$APP_DIR/linux/packaging/$pinned_id.desktop"
    if [ -f "$desktop" ]; then
        expect_id "desktop Icon" "$(one '^Icon=.*' "$desktop" 's/^Icon=//')"
        expect_id "desktop StartupWMClass" "$(one '^StartupWMClass=.*' "$desktop" 's/^StartupWMClass=//')"
    else
        echo "  app identity: $desktop is missing" >&2; identity_ok=0
    fi
    [ -f "$KOTLIN" ] || { echo "  app identity: $KOTLIN is missing (is the Kotlin package named for the id?)" >&2; identity_ok=0; }

    # Channels: "<key> <name>" pairs, each against its Dart file and Kotlin constant.
    while read -r key dart_file kotlin_const; do
        want="$(grep -E "^channel\.$key " "$IDENTITY" | tr -d '\r' | cut -d' ' -f2)"
        dart_value="$(one "channelName = '[^']+'" "$APP_DIR/lib/src/$dart_file" "s/.*'([^']+)'.*/\1/")"
        kotlin_value="$(one "const val $kotlin_const = \"[^\"]+\"" "$KOTLIN" 's/.*"([^"]+)".*/\1/')"
        if [ -z "$want" ] || [ "$dart_value" != "$want" ] || [ "$kotlin_value" != "$want" ]; then
            echo "  channel $key: pin '$want' / Dart '$dart_value' / Kotlin '$kotlin_value'" >&2
            identity_ok=0
        fi
        case "$want" in "$pinned_id"/*) ;; *) echo "  channel $key: '$want' is not under $pinned_id" >&2; identity_ok=0 ;; esac
    done <<'CHANNELS'
paths app_directories.dart PATHS_CHANNEL
microphone microphone_permission.dart MICROPHONE_CHANNEL
model model_preparation.dart MODEL_CHANNEL
save transcript/file_saver.dart SAVE_CHANNEL
CHANNELS

    # A fifth channel nobody pinned is the same defect waiting.
    # Any quoted string that begins with the app id and a slash counts as a channel.
    known="$(grep -E '^channel\.' "$IDENTITY" | tr -d '\r' | cut -d' ' -f2 | sort)"
    found="$(grep -rhoE "[\"']${pinned_id//./\\.}/[A-Za-z0-9_./-]+[\"']" "$APP_DIR/lib" "$KOTLIN" 2>/dev/null \
             | tr -d "\"'" | sort -u || true)"
    if [ "$known" != "$found" ]; then
        echo "  channels in code: $(echo $found) / pinned: $(echo $known)" >&2; identity_ok=0
    fi
fi
if [ "$identity_ok" -eq 1 ]; then
    pass "app id and the four method channels agree everywhere they are spelled"
else
    fail "app identity or a channel name disagrees with $IDENTITY"
fi

if [ "$status" -eq 0 ]; then
    echo "Conventions ok — the mechanizable ones. The rest are in Docs/CONVENTIONS.md"
    echo "and are a reader's job, not this script's."
fi
exit "$status"
