#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JULIA_BIN="${JULIA:-$(command -v julia || echo "$HOME/.local/bin/julia")}"
exec "$JULIA_BIN" --startup-file=no --compile=min "$ROOT/deps/build.jl"
