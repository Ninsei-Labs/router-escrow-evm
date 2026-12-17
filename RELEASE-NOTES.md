# Next testnet contracts release

## Candidate

- Commit: the tip of `main` when this note is merged.
- Network: Arbitrum Sepolia (`421614`).
- Tag: `contracts-testnet-2026.12.04-fix`.
- Compiler and toolchain: pinned by `foundry.toml` and the CI workflows.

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

The steps are in README.md, "Releasing". After the SDK release, bump the remaining client pins; the node and the site
do not receive automatic pin pull requests.

## Release-owner checks

- `ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL` is present, so that `ci` runs the fork deployment check; without an archive
  endpoint that check is skipped.
- The existing `deployments/evm/arbitrum-sepolia.json` passes the reusable-registry preflight.
- After deployment, the factory address, `cashier()`, `implementation()` and `implementationCodeHash()` match the
  manifest.
