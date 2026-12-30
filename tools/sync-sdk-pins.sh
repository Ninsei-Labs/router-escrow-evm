#!/usr/bin/env bash
# Compatibility wrapper for Linux/macOS callers of the old entry point. The implementation is Node and runs on
# Windows too: node tools/sync-sdk-pins.mjs --tag <tag> [--network <slug>[,<slug>...]] [--dry-run].
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec node "$ROOT/tools/sync-sdk-pins.mjs" "$@"
