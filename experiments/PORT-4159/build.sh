#!/bin/sh
# Usage: build.sh <output> [zig]. Run from anywhere; needs Zig 0.17.1.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
packages=$here/../../packages
exec "${2:-zig}" build-exe -lc -OReleaseSafe -femit-bin="$1" \
  --dep provider --dep provider-utils --dep openai-compatible -Mroot="$here/client.zig" \
  --dep provider --dep provider-utils -Mopenai-compatible="$packages/openai-compatible/src/index.zig" \
  --dep provider -Mprovider-utils="$packages/provider-utils/src/index.zig" \
  -Mprovider="$packages/provider/src/index.zig"
