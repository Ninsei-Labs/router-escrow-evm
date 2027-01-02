# Deployment manifests

One JSON file per VM and network: `deployments/<vm>/<network>.json`, written by `tools/record-deploy-manifest.sh`
for the direct-CREATE path or by `tools/deploy-createx.mjs` for a CreateX deployment
(see [Releasing](../docs/releases.md#releasing)). A release is tagged `contracts-testnet-<network>-*` or
`contracts-mainnet-<network>-*`; the legacy `contracts-testnet-*` / `contracts-mainnet-*` tags resolve to the
Arbitrum entries. One release tag may cover several networks; each network has its own manifest.
The file is opened as a pull request; it is never pushed straight to `main`. Every pull request that adds or changes
a manifest under `deployments/evm/` must include its detached OpenPGP signature `deployments/evm/<network>.json.asc`;
[Manifest integrity checks](../docs/manifest-checks.md) explain how to sign and verify it and which key is accepted.
`tools/sync-sdk-pins.mjs` verifies that signature with the pinned key and copies both the manifest and the `.asc`
file into the SDK; it refuses a manifest without a valid signature. Before the current file is overwritten,
the script copies it to `deployments/archive/<chainId>-<previous-tag>.json`: old orders remain on the old factory,
and a recovery page must still find that address.

A factory release keeps the network's existing maker registry: `artifacts.registry` carries the same address and its
original deployment transaction, and the broadcast contains no registry CREATE. The registry is deployed only for a
network with no reusable manifest, or when `DEPLOY_REGISTRY=true` is set on purpose to replace it. Record the
replacement manifest after migrating maker records.
A release with a registry CREATE uses the new registry and its transaction, so replacement is visible in the
manifest.

The file is the source of truth for the node and the clients. Do not copy addresses from a transaction log into a
config: read this file.

`tools/sync-sdk-pins.mjs` (run through the `tools/sync-sdk-pins.sh` wrapper on Linux/macOS, or directly with Node
on Windows) copies the reviewed manifest[s] to `Ninsei-Labs/sdk` and opens or updates a draft pin pull request there.
With one release tag it selects every `deployments/evm/*.json` whose `release.tag` equals the tag and puts them in
one SDK branch and one PR; `NETWORK`/`NETWORKS` narrows the selection. A re-run with the same tag updates the open
PR with the latest manifest instead of stopping at "already open". The SDK runs its own generator, so the generated
pin module is never edited in this repository.

```json
{
  "schema": 2,
  "vm": "evm",
  "network": "arbitrum-sepolia",
  "caip2": "eip155:421614",
  "chainRef": "421614",
  "status": "live",
  "release": {
    "tag": "contracts-testnet-2026.11.04",
    "commit": "930366a...",
    "toolchain": "0.8.38",
    "deployedAt": "2026-11-04T...Z"
  },
  "anchor": { "kind": "block", "value": "326005419" },
  "artifacts": {
    "factory": {
      "role": "factory", "kind": "contract",
      "address": "0x...", "addressFormat": "hex-20",
      "codeHash": "0x...", "hashKind": "keccak256",
      "tx": { "kind": "hash", "value": "0x..." }
    },
    "cashier":       { "role": "cashier", "kind": "contract", "address": "0x...", "addressFormat": "hex-20", "tx": { "kind": "hash", "value": "0x..." } },
    "registry":      { "role": "registry", "kind": "contract", "address": "0x...", "addressFormat": "hex-20", "tx": { "kind": "hash", "value": "0x..." } },
    "implementation":{ "role": "implementation", "kind": "contract", "address": "0x...", "addressFormat": "hex-20", "codeHash": "0x...", "hashKind": "keccak256", "tx": { "kind": "hash", "value": "0x..." } }
  },
  "transactions": [
    { "contract": "NinseiEscrowFactory", "address": "0x...", "tx": { "kind": "hash", "value": "0x..." } }
  ],
  "createx": {
    "address": "0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed",
    "deployer": "0x...",
    "contracts": {
      "factory": { "rawSalt": "0x...", "guardedSalt": "0x..." },
      "registry": { "rawSalt": "0x...", "guardedSalt": "0x..." }
    }
  }
}
```

`createx` is optional and present on a CreateX deployment; `contracts.registry` is present only when the registry was
created in the same broadcast. `rawSalt` is the permissioned CreateX salt (`deployer || 0x00 || release tail`) and
`guardedSalt` the `keccak256(abi.encode(deployer, rawSalt))` value CreateX uses for CREATE2. The transactions list
points at the CreateX call that emitted `ContractCreation` for the factory and, when deployed, the registry.

The envelope is VM-neutral: `vm`, `caip2`, `chainRef`, `anchor` and `artifacts`. This repository currently deploys
EVM only, so `vm` is `evm`, `anchor.kind` is `block`, and the artifacts are contracts. A future Tron, Solana or
Bitcoin manifest uses the same envelope with its own artifact kinds and anchor kind; the numeric chain id is derived
from `caip2`, not used as the primary key.

`registry` is required by schema 2: a live pin set without a registry cannot serve the node. `implementation` is read
from the factory after deployment, because it is created inside the factory's constructor and is not a top-level
CREATE. `factory.codeHash` is the policy hash the SDK exposes as `KNOWN_FACTORY_CODES`; `anchor.value` is the block
that contains the factory creation transaction. `transactions` uses typed references (`hash`, `signature`, `txid`)
so the same shape can carry a Solana signature or a Bitcoin txid later. On a reuse release `transactions` lists only
the current broadcast, so the registry is absent there; `artifacts.registry.tx` keeps its original deployment
transaction.

Schema 1 files are archive-only. Do not add new schema 1 manifests; the SDK generator refuses them.

