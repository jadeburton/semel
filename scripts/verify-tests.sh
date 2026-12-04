#!/bin/bash
# verify-tests.sh: runs a test bundle again and compares, to show its result is a function
# of its inputs (B-172, docs/superpowers/specs/2026-12-03-semel-test-leaves-design.md).
#
#   scripts/verify-tests.sh [--data name=folder]… [--class Module.Class]… [--jobs N] [--timeout S] [--keep] <bundle.xctest>
#
# A bundle a formula makes a node (TestBundleRunner) publishes a result the cache keeps as a
# function of its inputs. This is the evidence that it is one. The bundle runs confined, in
# the environment the node gives it and nothing else, twice as the node runs it: a test whose
# result differs between those two depends on what no input explains (elapsed time,
# scheduling, an address), and fails the check. It then runs once for each declared input
# moved: the clock (far ahead, far back, a year's last second, a daylight-saving change),
# the time zone, the locale, the random seed, and the caller's own environment variables
# added. A test that differs there depends on that input, which is part of the node's key,
# so it is reported as information and fails nothing.
#
# A client, not a node: comparing runs is a matter of runs, which the engine does not have,
# and a pass here gates nothing in the graph. Exit status: 0 when the node's own runs agree
# and pass, 1 when they differ or fail, 2 when the check could not be made (a run without the
# conditions library in it is never taken for one with).
#
# --data name=folder lays folder at name in each run's working folder, as the node lays its
# data inputs: `--data testdata=~/app/testdata`. --class, repeated, runs those classes alone:
# the ones a walk admits. --keep leaves each run's log, and says where.
#
# A run that does not finish (each has --timeout seconds, 1800 unless given) is never compared: the tests it did not
# reach did not differ. It is named with the test it was in, as a failure under the node's
# own conditions and as information under a moved input.

set -euo pipefail

usage() {
    sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

DATA=()
CLASSES=()
JOBS=3
KEEP=""
TIMEOUT=1800
BUNDLE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --data)  DATA+=("$2"); shift 2 ;;
        --class) CLASSES+=("$2"); shift 2 ;;
        --jobs)  JOBS="$2"; shift 2 ;;
        --keep)  KEEP=1; shift ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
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
if [ -n "$KEEP" ]; then
    trap 'echo "Each run'"'"'s log is kept in $WORK"' EXIT
else
    trap 'rm -rf "$WORK"' EXIT
fi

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

# name | what it moves: node (nothing, the node's own conditions) or the declared input it
# changes | clock shift in seconds, or @ a UTC moment to move it to | TZ | Foundation locale,
# or - for the user's own, which the node replaces (see test-conditions/SemelTestConditions.m)
# | random seed | + to add the caller's environment variables to the node's
CONDITIONS=(
    "as-the-node|node|0|UTC|en_US|1|"
    "again|node|0|UTC|en_US|1|"
    "far-future|clock|2000000000|UTC|en_US|1|"
    "far-past|clock|-400000000|UTC|en_US|1|"
    "year-end|clock|@2030-12-31T23:59:58|UTC|en_US|1|"
    "summer-time-starts|clock|@2031-03-30T00:59:50|Europe/Berlin|en_US|1|"
    "kiritimati|zone|0|Pacific/Kiritimati|en_US|1|"
    "st-johns|zone|0|America/St_Johns|en_US|1|"
    "german|locale|0|UTC|de_DE|1|"
    "user-locale|locale|0|UTC|-|1|"
    "another-seed|seed|0|UTC|en_US|2|"
    "caller-environment|environment|0|UTC|en_US|1|+"
)

# The caller's environment, as it was, for the condition that adds it.
CALLER_ENVIRONMENT="$WORK/caller.environment"
export -p > "$CALLER_ENVIRONMENT"
DEVELOPER_FOLDER=$(xcode-select -p)

# The services a run may look up, as ToolSandbox.allowedServices lists them; every other
# lookup is denied, as the node denies it.
SERVICES=""
for service in com.apple.audio.AudioComponentRegistrar com.apple.backupd.sandbox.xpc com.apple.bsd.dirhelper \
               com.apple.coremedia.videodecoder com.apple.coremedia.videoencoder com.apple.trustd.agent; do
    SERVICES="$SERVICES (global-name \"$service\")"
done

# Each condition gets a working folder with the data laid in it, a profile confining writes
# to that folder, and a command line; the runs then go in parallel.
SELECTION=()
if [ ${#CLASSES[@]} -gt 0 ]; then
    SELECTION=(-XCTest "$(IFS=,; echo "${CLASSES[*]}")")
fi
for condition in "${CONDITIONS[@]}"; do
    IFS='|' read -r name moves shift zone locale seed environment <<< "$condition"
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
        # The environment the node gives a confined tool (LocalFileSystemTool) and the runner's
        # own variables (TestBundleRunner.environment), and nothing of the caller's: every
        # exported variable is taken out first. Exported by the shell, and semel-confine run
        # directly: /usr/bin/env and /usr/bin/timeout are protected programs, which macOS strips
        # the DYLD_* variables from.
        printf 'while read -r variable; do unset "$variable" 2> /dev/null; done < <(compgen -e)\n'
        if [ "$environment" = "+" ]; then
            printf 'source %q\n' "$CALLER_ENVIRONMENT"
        fi
        printf 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME=%q TMPDIR=%q DEVELOPER_DIR=%q\n' "$folder" "$folder" "$DEVELOPER_FOLDER"
        printf 'export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 SWIFT_DETERMINISTIC_HASHING=1\n'
        printf 'export SEMEL_CLOCK_START=%q SEMEL_CLOCK_SHIFT=%q SEMEL_LOCALE=%q SEMEL_RANDOM_SEED=%q DYLD_INSERT_LIBRARIES=%q TZ=%q\n' \
            "$CLOCK_START" "$shift" "$locale" "$seed" "$WORK/libSemelTestConditions.dylib" "$zone"
        printf 'exec'
        printf ' %q' "$WORK/semel-confine" -t "$TIMEOUT" -f "$folder.sb" "$XCTEST" ${SELECTION[@]+"${SELECTION[@]}"} "$BUNDLE"
        printf ' > %q 2>&1\n' "$folder.log"
    } > "$folder.run"
done
# Each run's own exit ignored, so xargs, which stops starting runs once one is killed,
# starts them all: a run that was killed is found in its log below.
printf '%s\0' "$WORK"/*.run | xargs -0 -n 1 -P "$JOBS" bash -c 'bash "$0" 2> /dev/null || true' || true

outcomes() {
    # Class/method passed: one word for the test, so a line splits on spaces.
    grep -oE "Test Case '-\[[^]]+\]' (passed|failed)" "$1" | sed -E "s/Test Case '-\[([^ ]+) ([^]]+)\]' (passed|failed)/\1\/\2 \3/" | sort || true
}

STATUS=0
BASELINE="$WORK/as-the-node"
printf '%-20s %-12s %s\n' "condition" "moves" "result"
for condition in "${CONDITIONS[@]}"; do
    IFS='|' read -r name moves _ <<< "$condition"
    log="$WORK/$name.log"
    if ! grep -q "^semel-test-conditions: active" "$log"; then
        printf '%-20s %-12s %s\n' "$name" "$moves" "not checked: the conditions library did not load"
        STATUS=2
        continue
    fi
    # Finished when xctest says how the whole selection ended, the last suite line.
    if ! grep -qE "^Test Suite '(All tests|Selected tests)' (passed|failed)" "$log"; then
        running=$({ grep -oE "Test Case '-\[[^]]+\]' started" "$log" || true; } | tail -1 \
            | sed -E "s/Test Case '-\[([^ ]+) ([^]]+)\]' started/\1\/\2/")
        printf '%-20s %-12s %s\n' "$name" "$moves" "did not finish${running:+, in $running}"
        echo "${running:-before-the-first-test} $moves $name unfinished" >> "$WORK/unfinished"
        continue
    fi
    summary=$({ grep -E "Executed [0-9]+ tests?," "$log" || true; } | tail -1 | sed -E 's/^[[:space:]]*//; s/ in [0-9.]+ \([0-9.]+\) seconds//')
    printf '%-20s %-12s %s\n' "$name" "$moves" "${summary:-no tests ran}"
    outcomes "$log" > "$WORK/$name.outcomes"
done
# A run that did not finish counts as a difference in the test it was in, and nowhere else.
[ -f "$WORK/unfinished" ] && cat "$WORK/unfinished" > "$WORK/differences.unfinished"

# Each test whose outcome differs from the node's run, with the condition and what it moved.
: > "$WORK/differences"
[ -f "$WORK/differences.unfinished" ] && cut -d' ' -f1-3 "$WORK/differences.unfinished" >> "$WORK/differences"
for condition in "${CONDITIONS[@]}"; do
    IFS='|' read -r name moves _ <<< "$condition"
    [ "$name" = "as-the-node" ] || [ ! -f "$WORK/$name.outcomes" ] && continue
    { diff "$BASELINE.outcomes" "$WORK/$name.outcomes" || true; } | grep '^[<>]' | sed -E 's/^[<>] //; s/ (passed|failed)$//' \
        | sort -u | sed "s/\$/ $moves $name/" >> "$WORK/differences" || true
done

UNEXPLAINED=$(awk '$2 == "node" { print $1 }' "$WORK/differences" | sort -u)
if [ -n "$UNEXPLAINED" ]; then
    echo
    echo "Differ between two runs as the node runs them; no input explains it:"
    printf '%s\n' "$UNEXPLAINED" | sed 's/^/    /'
    if [ "$STATUS" -eq 0 ]; then STATUS=1; fi
fi
DEPENDS=$(awk '$2 != "node" { print $1 " " $2 }' "$WORK/differences" | sort -u \
    | awk '{ inputs[$1] = ($1 in inputs) ? inputs[$1] ", " $2 : $2 } END { for (test in inputs) print test " (" inputs[test] ")" }' | sort)
if [ -n "$DEPENDS" ]; then
    echo
    echo "Depend on a declared input, part of the node's key (information):"
    printf '%s\n' "$DEPENDS" | sed 's/^/    /'
fi
if [ ! -s "$BASELINE.outcomes" ] && [ "$STATUS" -ne 2 ]; then
    echo "The bundle ran no tests as the node runs it; see $BUNDLE"
    STATUS=2
fi
if grep -q ' failed$' "$BASELINE.outcomes" 2>/dev/null; then
    echo
    echo "Fail as the node runs them:"
    grep "failed$" "$BASELINE.outcomes" | sed -E 's/ failed$//; s/^/    /'
    if [ "$STATUS" -eq 0 ]; then STATUS=1; fi
fi
echo
case "$STATUS" in
    0) echo "The node's runs agree and pass." ;;
    1) echo "Not a function of its inputs: see the tests above." ;;
    *) echo "The check could not be made." ;;
esac
exit "$STATUS"
