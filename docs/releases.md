# Contract release checks

## The deployment order: what counts as success

0. **The factory and its vault are deployed together.** `Deploy.s.sol` deploys `NinseiEscrowFactory`; its constructor
   deploys the implementation and the one `NinseiFeeVault`, and the script returns `factory`, `cashier()` and the
   optional registry. There is no fee environment variable: the rate and recipient are signed into every quote.

   ```bash
   DEPLOY_REGISTRY=true forge script script/Deploy.s.sol \
     --rpc-url <rpc> --account <account> --sender <address> --broadcast
   ```

See [the address record](manifests.md) for the acceptance checks.

## Releasing

One script deploys, a PR records the addresses.

No workflow in this repository sends a transaction. A release is deployed with `forge script`, one or several
selected networks in one run, from a clean checkout of a commit that is on `main` and whose `ci` and `security`
runs are green.

`tools/evm-networks.json` lists the networks, chain ids, gas token and optional explorer verifier. `--network` accepts
one slug, several slugs (comma-separated or repeated) or `all`; `all` means the eight mainnet networks, never the
testnet (name Arbitrum Sepolia explicitly to include it). A multi-network run preflights every selected network first
and prints one table with chain id, predicted addresses, balance, estimated cost, required funding and shortfall; the
CreateX code hash is verified before the table. One `--release-id` and one `--tag` are passed unchanged to every
network, so every manifest of that release carries the same `release.tag`. If any network is short, nothing is sent
and every shortfall is named.
Multi-network RPCs come from `RPC_URL_<CHAINID>` or `RPC_URL_<NETWORK_SLUG_UPPER>` where a slug's hyphens become
underscores (`arbitrum-sepolia` → `RPC_URL_ARBITRUM_SEPOLIA`, or `RPC_URL_421614`); `--rpc-url` is single-network
only. A reused registry address is shown per network but not required to be identical across networks (the factory
takes the registry as an order parameter); a new registry created by `--deploy-registry` is required to match on
every selected network. `contracts-mainnet-<network>-*` and `contracts-testnet-<network>-*` tags still resolve per network for old
tooling; legacy `contracts-mainnet-*` and `contracts-testnet-*` resolve to Arbitrum One and Arbitrum Sepolia.

The preferred deployment goes through the canonical CreateX contract with a permissioned CREATE2 salt. The same
deployer, build and `RELEASE_ID` give the same addresses on every network; the factory and optional registry are
created in one Forge script run. The operator is a Node script and runs on Linux and Windows (Node 24 + Foundry;
set `FORGE_BIN`, `CAST_BIN` or `FOUNDRY_DIR` when Foundry is not on `PATH`). It never stores a private key.

1. Preflight only; nothing is sent. The script checks the RPC chain id, CreateX runtime code hash, predicted factory
   (and registry) addresses, deployer balance, gas estimate with buffer, required funding and shortfall. A shortfall
   refuses the run.

   ```bash
   export RPC_URL=<rpc> DEPLOYER=<address> RELEASE_ID=<release-id> TAG=<tag>
   node tools/check-fingerprint.mjs --teeth
   node tools/deploy-createx.mjs --network arbitrum-sepolia
   ```

   On a network that already has a manifest the factory release keeps the existing registry and its makers'
   records: do not pass `--deploy-registry`. Replacing a recorded registry requires both `--deploy-registry` and
   `--replace-registry` (and a maker migration); the script refuses the replacement without the explicit flag.

   For several networks in one preflight/deploy, pass `--network network-a,network-b` (or `--network all`) and set
   `RPC_URL_<CHAINID>` per network; no transaction is sent if any selected network is short. In the broadcast step
   the coordinator runs each network's single-network flow in turn with the same `releaseId` and tag.

2. Broadcast with the Foundry account, after the dry run is clean. `--account` is the normal path; for a local test
   chain only, `--private-key-env NAME` reads the key from an environment variable.

   ```bash
   node tools/deploy-createx.mjs --network arbitrum-sepolia \
     --account <foundry-account> --broadcast --confirm
   ```

   The script reads the CreateX `ContractCreation` events, compares the actual addresses with the predictions,
   checks the code hash, `cashier()`, `implementation()` and `implementationCodeHash()`, archives the previous
   manifest and writes `deployments/evm/<network>.json` through `tools/deploy-manifest.mjs`.

   If the broadcast completed but the manifest or verification step failed, do not send again: `--resume` reads the
   existing `broadcast/DeployCreateX.s.sol/<chainId>/run-latest.json` and continues from events and post-checks
   without sending a transaction. A registry replacement that failed on its second transaction can be recorded
   against the existing registry by running `--resume` without `--deploy-registry`.

   If a multi-network broadcast stops partway (one network failed after earlier ones were sent), do not rerun the
   multi-network command: it will refuse the already-deployed networks in preflight. Finish each already-deployed
   network with the single-network `--resume` (or `--verify-only` once its manifest exists), then run each remaining
   network with the single-network `--broadcast --confirm` command.

3. Verification runs after the manifest is written when the network has a `verify` block and its API key is set
   (Arbitrum Sepolia and Arbitrum One use `ARBISCAN_API_KEY`; Ethereum, BSC and Base have their Etherscan keys).
   Each `forge verify-contract` uses `--watch --retries 120 --delay 15` and a hard timeout; a pending first Arbiscan
   answer is expected. Add `--require-verify` to refuse a deployment without verifier readiness, or `--skip-verify` to
   skip deliberately. If verification fails after a broadcast, finish it with
   `node tools/deploy-createx.mjs --network <network> --verify-only --require-verify`; it reads the manifest and
   sends no transaction. Ethereum, BNB Smart Chain, Base, Arbitrum and Arbitrum Sepolia use their Etherscan-family
   keys; Monad and Sei use the Etherscan V2 key (`ETHERSCAN_API_KEY`); Robinhood and Arc use Blockscout with no API
   key (`robinhoodchain.blockscout.com/api/` and `explorer.arc.io/api/`). Sources verified are the factory,
   `NinseiEscrow` at `implementation()`, `NinseiFeeVault` at `cashier()`, and the registry.

4. Open a pull request here with `deployments/`, and the SDK pin pull request with the script. Both are reviewed
   before they are merged.

   ```bash
   SDK_TOKEN="$(gh auth token)" bash tools/sync-sdk-pins.sh
   ```

5. Publish the GitHub Release with the tag on the deployed commit. It is a record and starts nothing.

The direct-CREATE path (`forge script script/Deploy.s.sol` + `tools/record-deploy-manifest.sh`) remains available for
old tooling; new releases should use `tools/deploy-createx.mjs`. It also records an optional `createx` block in the
manifest with the CreateX address, deployer, and raw/guarded salts for factory and registry.

See [manifest integrity checks](manifest-checks.md) and the [deployment manifests](../deployments/README.md).
