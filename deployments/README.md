# Deployment manifests

One JSON file per chain, written by the `deploy` workflow when a `contracts-testnet-*` or `contracts-mainnet-*`
release is published. The file is opened as a pull request; it is never pushed straight to `main`. Before the
current file is overwritten, the workflow copies it to `deployments/archive/<chainId>-<previous-tag>.json`: old
orders remain on the old factory, and a recovery page must still find that address.

The file is the source of truth for the node and the clients. Do not copy addresses from a transaction log into a
config: read this file.

```json
{
  "schema": 1,
  "network": "arbitrum-sepolia",
  "chainId": 421614,
  "tag": "contracts-testnet-2026.10.21",
  "commit": "4589247...",
  "compiler": "0.8.37",
  "deployedAt": "2026-10-21T...Z",
  "factory": { "address": "0x...", "transaction": "0x..." },
  "cashier": { "address": "0x...", "transaction": "0x..." },
  "registry": { "address": "0x...", "transaction": "0x..." },
  "implementation": { "address": "0x...", "codehash": "0x..." },
  "transactions": [
    { "contract": "NinseiEscrowFactory", "address": "0x...", "transaction": "0x..." }
  ]
}
```

`registry` is `null` when the deployment did not include `NinseiMakerRegistry`. `implementation` is read from the
factory after deployment, because it is created inside the factory constructor and is not a top-level CREATE.
