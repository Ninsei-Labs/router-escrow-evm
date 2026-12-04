# Next testnet contracts release

## Candidate

- Commit: the tip of `main` when this note is merged.
- Network: Arbitrum Sepolia (`421614`).
- Tag: `contracts-testnet-2026.12.04`.
- Compiler and toolchain: pinned by `foundry.toml` and the release workflows.

## Changes since `contracts-testnet-2026.11.04`

- The factory records one escrow per salt and refuses a second quote with the same salt, so the recovery search key
  identifies at most one order.
- A factory-only release reuses the network's maker registry; the registry is deployed only for a network without a
  reusable manifest or through the explicit replacement path.
- The release workflow records the deployment manifest and opens the SDK pin pull request from the reviewed manifest.
- The release gates use Node 24.23.0, Foundry 1.10.1, Semgrep 1.188.0 and Echidna 2.4.0; the fuzz suite covers
  both settlement directions, the birth refusals and ETH conservation.
- Deployment checks, source fingerprinting and the contract test gates are current on the candidate commit.

## Deliberately outside this release

- The post-mainnet review items: release from a commit whose checks passed, and the mainnet approval and key handling.
- A maker registry replacement and its migration procedure.
- Generated deployment pins for every client.
- Maker exposure caps and a performance bond.
- Proof-based unilateral settlement.
- Bounded settlement-event discovery; the reader is implemented in the SDK and does not change these contracts.

## Release sequence

1. Merge this note and let `main` finish its checks.
2. Create the tag on the merged `main` commit. The tag must point at a commit on `main`.
3. The release workflow runs the security gate, deploys the new factory and reuses the existing network registry.
4. The workflow opens the address manifest pull request in this repository and a draft SDK pin pull request in
   `Ninsei-Labs/sdk`.
5. Merge the manifest pull request, then review and merge the SDK pin pull request.
6. Bump the remaining client pins after the SDK release; the node, site and recovery page do not receive automatic
   pin pull requests.

## Release-owner checks

- `DEPLOY_PR_TOKEN` can read and write this repository and `Ninsei-Labs/sdk`, including pull requests.
- The network's RPC secret and verifier key are present in the `contracts-testnet` environment.
- `ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL` is present if the release run must execute the fork deployment check; without an
  archive endpoint that check is skipped.
- The existing `deployments/evm/arbitrum-sepolia.json` passes the reusable-registry preflight.
- After deployment, the factory address, `cashier()`, `implementation()` and `implementationCodeHash()` match the
  manifest.
