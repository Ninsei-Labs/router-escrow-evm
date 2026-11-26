#!/usr/bin/env bash
# Prove the differential suite is not blind: apply one mutation at a time to the Fe model, rebuild, and require the
# Solidity/Fe comparison to fail. The source is restored on exit, including after a failed build.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FE_BIN="${FE_BIN:-fe}"
FORGE_BIN="${FORGE_BIN:-forge}"
FE_DIR="$(cygpath -w "$ROOT/fe" 2>/dev/null || printf '%s' "$ROOT/fe")"
SRC="$ROOT/fe/src/lib.fe"
BACKUP="$(mktemp)"
cp "$SRC" "$BACKUP"

restore() {
  cp "$BACKUP" "$SRC"
  "$FE_BIN" build "$FE_DIR" >/dev/null 2>&1 || true
  rm -f "$BACKUP"
}
trap restore EXIT

mutate() {
  local name="$1"
  local old="$2"
  local new="$3"
  python3 - "$(cygpath -w "$SRC" 2>/dev/null || printf '%s' "$SRC")" "$old" "$new" <<'PY'
import sys
from pathlib import Path
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
p = Path(path)
s = p.read_text(encoding="utf-8")
if old not in s:
    raise SystemExit("mutation target not found")
p.write_text(s.replace(old, new, 1), encoding="utf-8")
PY
  "$FE_BIN" build "$FE_DIR" >/dev/null
  if FE_DIFFERENTIAL=true "$FORGE_BIN" test --match-path test/FeDifferential.t.sol --evm-version cancun >/tmp/fe-mutation.log 2>&1; then
    echo "mutation $name: NOT CAUGHT" >&2
    exit 1
  fi
  echo "mutation $name: caught"
  cp "$BACKUP" "$SRC"
  "$FE_BIN" build "$FE_DIR" >/dev/null
}

mutate "claim ignores the ready mark" \
  "if !store.ready && now < (store.ready_by as u256) {" \
  "if now < (store.ready_by as u256) {"

mutate "refund ignores the ready mark" \
  "(now >= (store.ready_by as u256) || store.ready)" \
  "(now >= (store.ready_by as u256))"

mutate "sell payout drops the fee" \
  "store.amount - store.fee" \
  "store.amount"

mutate "birth rejects the fee cap boundary" \
  "if fee_bps > MAX_FEE_BPS {" \
  "if fee_bps >= MAX_FEE_BPS {"
