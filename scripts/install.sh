#!/bin/sh
#
# Builds Semel for release and links its programs into a folder on the PATH, so that
# `semel`, `semel-swift` and the rest run from any directory by name.
#
# Links, not copies. Each program finds what it runs beside its own executable after
# resolving links: `semel` starts the `semelserv` beside it, and the test runner finds
# `semel-confine` and `libSemelTestConditions.dylib` there. A link keeps them together,
# and a later `scripts/build.sh -c release` updates every linked program in place.
#
# Usage:
#   scripts/install.sh                      # links into ~/.local/bin
#   scripts/install.sh --prefix /usr/local  # links into /usr/local/bin
#   scripts/install.sh --no-build           # links what the last release build left

set -eu

prefix="$HOME/.local"
build=yes

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)
            [ $# -ge 2 ] || { printf 'scripts/install.sh: --prefix needs a folder\n' >&2; exit 2; }
            prefix="$2"
            shift 2
            ;;
        --no-build)
            build=no
            shift
            ;;
        *)
            printf 'scripts/install.sh: unknown argument: %s\n' "$1" >&2
            printf 'usage: scripts/install.sh [--prefix <folder>] [--no-build]\n' >&2
            exit 2
            ;;
    esac
done

repository="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repository"

if [ "$build" = yes ]; then
    scripts/build.sh build -c release
fi

products="$(scripts/build.sh build -c release --show-bin-path)"
binFolder="$prefix/bin"
mkdir -p "$binFolder"

for program in semel semelserv semel-swift semel-clang semel-watch semel-monitor semel-cache; do
    built="$products/$program"
    if [ ! -x "$built" ]; then
        printf 'scripts/install.sh: %s was not built; run without --no-build\n' "$built" >&2
        exit 1
    fi
    link="$binFolder/$program"
    if [ -e "$link" ] && [ ! -L "$link" ]; then
        printf 'scripts/install.sh: %s exists and is not a link; leaving it, and not linking %s\n' "$link" "$program" >&2
        continue
    fi
    ln -sfn "$built" "$link"
    printf 'Linked %s -> %s\n' "$link" "$built"
done

case ":$PATH:" in
    *":$binFolder:"*)
        printf 'Done: run semel from any directory.\n'
        ;;
    *)
        printf '%s is not on your PATH. Add this line to your shell profile (~/.zshrc):\n' "$binFolder"
        printf '    export PATH="%s:$PATH"\n' "$binFolder"
        ;;
esac
