#!/usr/bin/env bash
# Record a deployed release as a reviewable manifest.
#
# This is the shell half of tools/deploy-manifest.mjs: it reads the Foundry broadcast, the factory state and the
# factory transaction receipt, then lets the Node tool write the VM-neutral JSON. It runs from the deploy workflow
# and can be run locally with the same environment variables.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${NETWORK:?NETWORK is required}"
: "${TAG:?TAG is required}"
: "${COMMIT:?COMMIT is required}"
: "${RPC_URL:?RPC_URL is required}"
: "${CHAIN_ID:?CHAIN_ID is required}"

chain="$CHAIN_ID"
if [ -z "$chain" ]; then
  echo "::error::the deploy step did not report a chain id"
  exit 1
fi

run="broadcast/Deploy.s.sol/$chain/run-latest.json"
if [ ! -f "$run" ]; then
  echo "::error::no broadcast file at $run"
  exit 1
fi

manifest="deployments/evm/$NETWORK.json"

# Read one field from the factory CREATE record in the broadcast file.
read_factory_field() {
  node -e '
    const [file, field] = process.argv.slice(1);
    const j = JSON.parse(require("node:fs").readFileSync(file, "utf8"));
    const t = (j.transactions || []).find((x) => x.transactionType === "CREATE" && x.contractName === "NinseiEscrowFactory");
    if (!t) { console.error("no factory in the broadcast file"); process.exit(1); }
    process.stdout.write(String(t[field]));
  ' "$run" "$1"
}

factory="$(read_factory_field contractAddress)"
factory_tx="$(read_factory_field hash)"
if [ -z "$factory" ] || [ -z "$factory_tx" ]; then
  echo "::error::the broadcast file has no factory address or transaction"
  exit 1
fi

block="$(cast receipt "$factory_tx" blockNumber --rpc-url "$RPC_URL" | tr -d '[:space:]')"
if [ -z "$block" ]; then
  echo "::error::the factory transaction has no block number"
  exit 1
fi

# A FAILED `cast code` MUST NOT BECOME A HASH. It runs inside a command substitution, so errexit does not see its
# status; an empty answer would otherwise be hashed and written as the factory code hash.
factory_code="$(cast code "$factory" --rpc-url "$RPC_URL" | tr -d '[:space:]')"
if [ -z "$factory_code" ] || [ "$factory_code" = "0x" ]; then
  echo "::error::cast code returned no factory bytecode for $factory"
  exit 1
fi
factory_codehash="$(cast keccak "$factory_code" | tr -d '[:space:]')"
if [ -z "$factory_codehash" ] || ! printf '%s' "$factory_codehash" | grep -Eq '^0x[0-9a-fA-F]{64}$'; then
  echo "::error::the factory code hash is not a 32-byte hex value"
  exit 1
fi
implementation="$(cast call "$factory" "implementation()(address)" --rpc-url "$RPC_URL" | tr -d '[:space:]')"
codehash="$(cast call "$factory" "implementationCodeHash()(bytes32)" --rpc-url "$RPC_URL" | tr -d '[:space:]')"
cashier="$(cast call "$factory" "cashier()(address)" --rpc-url "$RPC_URL" | tr -d '[:space:]')"
compiler="$(sed -n 's/^solc_version *= *"\([^"]*\)".*/\1/p' foundry.toml | head -1)"

# OLD ORDERS STAY ON THE OLD FACTORY. Keep the previous manifest under the tag that produced it before the current
# one is overwritten: the file is the only place a recovery page can find that factory.
if [ -f "$manifest" ]; then
  old_tag="$(node -e '
    const j = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
    process.stdout.write(String(j.release && j.release.tag || j.tag || "previous").replace(/[^A-Za-z0-9._-]/g, "_"));
  ' "$manifest")"
  mkdir -p deployments/archive
  cp "$manifest" "deployments/archive/$chain-$old_tag.json"
fi

# A FACTORY-ONLY RELEASE KEEPS THE NETWORK REGISTRY. `deploy-manifest.mjs` reads the previous artifact and carries
# its original transaction; a registry CREATE in the current broadcast still wins as the explicit replacement.
registry_args=()
if [ -f "$manifest" ]; then
  registry_args=(--registry-from "$manifest")
fi

node tools/deploy-manifest.mjs \
  --run "$run" --network "$NETWORK" --tag "$TAG" --commit "$COMMIT" --compiler "$compiler" \
  --implementation "$implementation" --codehash "$codehash" --cashier "$cashier" \
  --factory-codehash "$factory_codehash" --block "$block" \
  --out "$manifest" ${registry_args[@]+"${registry_args[@]}"}
