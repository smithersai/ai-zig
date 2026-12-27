#!/usr/bin/env bash
# Check the three README snippets in a separate consuming project.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
ln -s "$root" "$work/ai-zig"
mkdir "$work/consumer"
cd "$work/consumer"
zig init --minimal
# The first Zig blocks under Installation and Quick Start are meant to
# work together. Fail if an edit removes a block or replaces its language.
awk -v deps=deps.txt -v imports=imports.txt -v example=main.zig '
  /^## Installation$/ { section = 1; next }
  /^## Quick Start$/ { section = 2; next }
  /^## / { section = 0 }
  /^\x60\x60\x60zig$/ && section {
    output = section == 1 ? (++install == 1 ? deps : imports) : example
    next
  }
  /^\x60\x60\x60/ && output { if (output == example) exit; output = ""; next }
  output { print > output }
' ../ai-zig/README.md
for file in deps.txt imports.txt main.zig; do test -s "$file"; done
awk '/^    \.fingerprint/ {
  print "    .dependencies = .{"
  while ((getline line < "deps.txt") > 0) print line
  print "    },"
}
{ print }' build.zig.zon >manifest
mv manifest build.zig.zon
cat >build.zig <<'ZIG'
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const exe = b.addExecutable(.{
        .name = "quick-start",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
ZIG
cat imports.txt >>build.zig
printf '%s\n' '    b.installArtifact(exe);' '}' >>build.zig
zig build
actual=$(./zig-out/bin/quick-start 2>&1)
if [[ "$actual" != 'Hello!' ]]; then
    printf 'Expected Hello! and received %s\n' "$actual" >&2
    exit 1
fi
printf 'README quick start passed\n'
