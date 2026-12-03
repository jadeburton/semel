#!/bin/bash
# verify-tests.sh: runs a test bundle again under conditions its result must not depend on,
# and compares (B-172, docs/superpowers/specs/2026-12-02-semel-test-nodes-design.md).
#
#   scripts/verify-tests.sh [--data name=folder]… [--class Module.Class] [--jobs N] <bundle.xctest>
#
# A bundle a formula makes a node (TestBundleRunner) publishes a result the cache keeps as a
# function of its inputs. This is the evidence that it is one: the bundle runs, confined as
# the node runs it, once as the node does and then again with the clock moved (far ahead,
# far back, a year's last second, a daylight-saving change), in other time zones and in a
# German locale. Every run must pass the same tests. A difference names the test and the
# condition, and is that test's bug.
#
# A client, not a node: comparing runs is a matter of runs, which the engine does not have,
# and a pass here gates nothing in the graph. Exit status: 0 when every run agrees, 1 when
# one differs, 2 when the check could not be made (a run without the clock library in it is
# never taken for a shifted one).
#
# --data name=folder lays folder at name in each run's working folder, as the node lays its
# data inputs: `--data testdata=~/app/testdata`.

set -euo pipefail

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

DATA=()
CLASS=""
JOBS=3
BUNDLE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --data)  DATA+=("$2"); shift 2 ;;
        --class) CLASS="$2"; shift 2 ;;
        --jobs)  JOBS="$2"; shift 2 ;;
        -h|--help) usage ;;
        -*) echo "verify-tests: unknown option $1" >&2; usage ;;
        *)  BUNDLE="$1"; shift ;;
    esac
done
[ -n "$BUNDLE" ] && [ -d "$BUNDLE" ] || usage
BUNDLE=$(cd "$BUNDLE" && pwd -P)

HERE=$(cd "$(dirname "$0")" && pwd -P)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/semel-verify-tests.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

XCTEST=$(xcrun --find xctest)
if codesign -dv "$XCTEST" 2>&1 | grep -q 'flags=.*runtime'; then
    echo "verify-tests: $XCTEST is signed with the hardened runtime, so the clock cannot be moved in it" >&2
    exit 2
fi

# The launcher and the library Semel ships (ShippedBinary), compiled here from their sources
# rather than taken from a build: the script then needs no Semel build, and never runs a
# launcher or a library older than the sources beside it. A second or two.
ROOT=$(cd "$HERE/.." && pwd -P)
clang -O1 -dynamiclib -framework Foundation -framework Security -o "$WORK/libSemelTestConditions.dylib" "$ROOT/test-conditions/SemelTestConditions.m"
clang -O1 -o "$WORK/semel-confine" "$ROOT/SemelNodeKit/Sources/semel-confine/main.c"

user_folder() {
    local real
    real=$(getconf "$1")
    (cd "$real" && pwd -P)
}
USER_TEMP=$(user_folder DARWIN_USER_TEMP_DIR)
USER_CACHE=$(user_folder DARWIN_USER_CACHE_DIR)

epoch_of() {
    date -j -u -f "%Y-%m-%dT%H:%M:%S" "$1" +%s
}
# The moment the node starts the wall clock at (TestBundleRunner.environment); every
# condition's shift is from it.
CLOCK_START=1767225600

# name | clock shift in seconds, or @ a UTC moment to move it to | TZ | Foundation locale, or - for
# the user's own, which the node replaces (see test-conditions/SemelTestConditions.m)
CONDITIONS=(
    "as-the-node|0|UTC|en_US"
    "again|0|UTC|en_US"
    "far-future|2000000000|UTC|en_US"
    "far-past|-400000000|UTC|en_US"
    "year-end|@2030-12-31T23:59:58|UTC|en_US"
    "summer-time-starts|@2031-03-30T00:59:50|Europe/Berlin|en_US"
    "kiritimati|0|Pacific/Kiritimati|en_US"
    "st-johns|0|America/St_Johns|en_US"
    "german|0|UTC|de_DE"
    "user-locale|0|UTC|-"
)

# The services a run may look up, as ToolSandbox.allowedServices lists them; every other
# lookup is denied, as the node denies it.
SERVICES=""
for service in com.apple.audio.AudioComponentRegistrar com.apple.backupd com.apple.backupd-helper \
               com.apple.backupd.sandbox.xpc com.apple.backupd.session.xpc com.apple.backupd.xpc com.apple.bsd.dirhelper \
               com.apple.coremedia.videodecoder com.apple.coremedia.videoencoder com.apple.trustd.agent; do
    SERVICES="$SERVICES (global-name \"$service\")"
done

# Each condition gets a working folder with the data laid in it, a profile confining writes
# to that folder, and a command line; the runs then go in parallel.
SELECTION=()
[ -n "$CLASS" ] && SELECTION=(-XCTest "$CLASS")
for condition in "${CONDITIONS[@]}"; do
    IFS='|' read -r name shift zone locale <<< "$condition"
    case "$shift" in
        @*) shift=$(( $(epoch_of "${shift#@}") - CLOCK_START )) ;;
    esac
    folder="$WORK/$name"
    mkdir -p "$folder"
    for entry in ${DATA[@]+"${DATA[@]}"}; do
        ln -s "$(cd "${entry#*=}" && pwd -P)" "$folder/${entry%%=*}"
    done
    cat > "$folder.sb" <<PROFILE
(version 1)
(allow default)
(deny network*)
(deny mach-lookup)
(allow mach-lookup $SERVICES)
(deny file-write*)
(allow file-write* (subpath "$folder") (subpath "$USER_TEMP") (subpath "$USER_CACHE")
                   (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/"))
PROFILE
    {
        printf 'cd %q\n' "$folder"
        # Exported by the shell, and semel-confine run directly: /usr/bin/env and /usr/bin/timeout
        # are protected programs, which macOS strips the DYLD_* variables from.
        # The node's random seed and clock start in every run (TestBundleRunner.environment).
        printf 'export SEMEL_CLOCK_START=%q SEMEL_CLOCK_SHIFT=%q SEMEL_LOCALE=%q SEMEL_RANDOM_SEED=1 DYLD_INSERT_LIBRARIES=%q TZ=%q\n' \
            "$CLOCK_START" "$shift" "$locale" "$WORK/libSemelTestConditions.dylib" "$zone"
        printf 'exec'
        printf ' %q' "$WORK/semel-confine" -t 1800 -f "$folder.sb" "$XCTEST" ${SELECTION[@]+"${SELECTION[@]}"} "$BUNDLE"
        printf ' > %q 2>&1\n' "$folder.log"
    } > "$folder.run"
done
printf '%s\0' "$WORK"/*.run | xargs -0 -n 1 -P "$JOBS" bash || true

outcomes() {
    grep -oE "Test Case '-\[[^]]+\]' (passed|failed)" "$1" | sed -E "s/Test Case '-\[(.*)\]' (passed|failed)/\1 \2/" | sort || true
}

STATUS=0
BASELINE="$WORK/as-the-node"
printf '%-20s %s\n' "condition" "result"
for condition in "${CONDITIONS[@]}"; do
    name=${condition%%|*}
    log="$WORK/$name.log"
    if ! grep -q "^semel-test-conditions: active" "$log"; then
        printf '%-20s %s\n' "$name" "not checked: the conditions library did not load"
        STATUS=2
        continue
    fi
    summary=$({ grep -E "Executed [0-9]+ tests?," "$log" || true; } | tail -1 | sed -E 's/^[[:space:]]*//; s/ in [0-9.]+ \([0-9.]+\) seconds//')
    printf '%-20s %s\n' "$name" "${summary:-no tests ran}"
    outcomes "$log" > "$WORK/$name.outcomes"
    if [ "$name" = "as-the-node" ]; then
        continue
    fi
    if ! diff -q "$BASELINE.outcomes" "$WORK/$name.outcomes" > /dev/null; then
        diff "$BASELINE.outcomes" "$WORK/$name.outcomes" | grep '^[<>]' | sed "s/^</    as the node:/; s/^>/    $name:/" || true
        if [ "$STATUS" -eq 0 ]; then STATUS=1; fi
    fi
done
if [ ! -s "$BASELINE.outcomes" ] && [ "$STATUS" -ne 2 ]; then
    echo "The bundle ran no tests as the node runs it; see $BUNDLE"
    STATUS=2
fi
if grep -q ' failed$' "$BASELINE.outcomes" 2>/dev/null; then
    echo "The bundle fails as the node runs it:"
    grep "failed$" "$BASELINE.outcomes" | sed 's/^/    /'
    if [ "$STATUS" -eq 0 ]; then STATUS=1; fi
fi
case "$STATUS" in
    0) echo "Every run agrees." ;;
    1) echo "The runs differ: the tests above depend on something no input declares." ;;
    *) echo "The check could not be made." ;;
esac
exit "$STATUS"
