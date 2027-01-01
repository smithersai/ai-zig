#!/bin/sh
# Usage: [ZIG=path/to/zig] experiments/PORT-4157/build.sh OUTPUT_DIR
# Runs the unit tests, then builds OUTPUT_DIR/bench. Needs Zig 0.17.1.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
pkg=$here/../../packages
zig=${ZIG:-zig}
mkdir -p "$1"
build() {
    "$zig" "$@" -OReleaseSafe -lc \
        --dep deepgram --dep provider-utils -Mroot="$here/bench.zig" \
        --dep provider --dep provider-utils -Mdeepgram="$pkg/deepgram/src/index.zig" \
        --dep provider -Mprovider-utils="$pkg/provider-utils/src/index.zig" \
        -Mprovider="$pkg/provider/src/index.zig"
}
build test
build build-exe -femit-bin="$1/bench"
