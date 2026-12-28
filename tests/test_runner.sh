#!/bin/sh
# Exercise the custom fork-based runner without loading any providers.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/fixture.zig" <<'ZIG'
const std = @import("std");

test "passes" {
    if (std.c.getenv("FIXTURE_SKIP_ALL") != null) return error.SkipZigTest;
}

test "skips" {
    return error.SkipZigTest;
}

test "fails on request" {
    if (std.c.getenv("FIXTURE_FAIL") != null) return error.FixtureFailure;
    return error.SkipZigTest;
}
ZIG

zig test -lc -j2 --test-runner test_runner.zig --test-no-exec -femit-bin="$tmp/tests" "$tmp/fixture.zig"
unset FIXTURE_SKIP_ALL FIXTURE_FAIL
"$tmp/tests" >"$tmp/out"
grep 'Tests  .*1 passed.*2 skipped.*(3)' "$tmp/out"
FIXTURE_SKIP_ALL=1 "$tmp/tests" >"$tmp/out"
grep 'Test Files  .*1 skipped' "$tmp/out"
grep 'Tests  .*3 skipped.*(3)' "$tmp/out"
if FIXTURE_FAIL=1 "$tmp/tests" >"$tmp/out" 2>&1; then
    echo "Runner unexpectedly accepted a failure" >&2
    exit 1
fi
grep 'Tests  .*1 failed.*1 passed.*1 skipped.*(3)' "$tmp/out"
