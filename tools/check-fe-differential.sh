#!/usr/bin/env bash
# Build the Fe model and run the Solidity/Fe differential suite. This is not part of the production build: the
# generated Fe bytecode is a test oracle, not a deployable contract.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FE_BIN="${FE_BIN:-fe}"
FORGE_BIN="${FORGE_BIN:-forge}"

command -v "$FE_BIN" >/dev/null 2>&1 || {
  echo "fe is not on PATH; install Fe 26.7.0 or set FE_BIN" >&2
  exit 1
}
command -v "$FORGE_BIN" >/dev/null 2>&1 || {
  echo "forge is not on PATH; set FORGE_BIN" >&2
  exit 1
}

case "$("$FE_BIN" --version)" in
  "fe 26.7."*) ;;
  *)
    echo "the differential model is pinned to Fe 26.7; got: $("$FE_BIN" --version)" >&2
    exit 1
    ;;
esac

cd "$ROOT"
"$FE_BIN" fmt --check fe/src/lib.fe
"$FE_BIN" build fe
FE_DIFFERENTIAL=true "$FORGE_BIN" test --match-path test/FeDifferential.t.sol --evm-version cancun "$@"
