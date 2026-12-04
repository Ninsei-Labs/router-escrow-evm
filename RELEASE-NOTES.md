# Next testnet contracts release

## Candidate

- Commit: the tip of `main` when this note is merged.
- Network: Arbitrum Sepolia (`421614`).
- Tag: `contracts-testnet-2026.12.04-fix`.
- Compiler and toolchain: pinned by `foundry.toml` and the release workflows.

## Changes since `contracts-testnet-2026.12.04`

- The SDK pin pull request now opens before the address pull request, so the SDK receives the newly recorded manifest.
- The release fails when the SDK pin step leaves no open pull request.
- Contract sources, bytecode and the deployment interface are unchanged from `contracts-testnet-2026.12.04`; this
  release validates the corrected SDK pin path.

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
