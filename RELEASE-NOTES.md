# Next testnet contracts release

## Candidate

- Commit: the tip of `main` when this note is merged.
- Deployed source: `3b5c97a8ceb7391e8f4ea9f7c667dd996e98a064` (the `release.commit` in the manifest).
- Network: Arbitrum Sepolia (`421614`).
- Tag: `contracts-testnet-2026.12.31`.
- Compiler and toolchain: pinned by `foundry.toml` and the CI workflows.

## Changes since `contracts-testnet-2026.12.04-fix`

- Hardened the escrow, factory, fee vault and maker registry: EIP-1167 clone shape guard, per-locker salt namespaces
  with the legacy lookup kept, claim tips bounded by the payout, `withdrawTo` recovery, dead fee-recipient checks, and
  `xmrAmount` exposed and sealed.
- Extended the invariant, differential and fuzz suites; the escrow, factory, fee vault and maker registry unit and
  invariant tests cover the new paths.
- Added CreateX deployment tooling: preflight, broadcast, resume, post-deployment checks and explorer verification for
  one network and for a multi-network release.
- Deployment manifests bind the chain and the broadcast commit; a factory release reuses the existing maker registry.
- Deployment manifests require a detached OpenPGP signature by the Ninsei Labs release key. CI verifies the changed
  manifest, and the SDK pin sync verifies and copies the `.asc` signature.
- Deployed the new factory, implementation and cashier on Arbitrum Sepolia. The existing maker registry is reused; the
  manifest records the new addresses and their code hashes.

## Deliberately outside this release

- Mainnet deployment and its approval.
- Token-funded orders.
- A maker registry replacement and its migration procedure.
- Generated deployment pins for every client.
- Maker exposure caps and a performance bond.
- Proof-based unilateral settlement.
- Bounded settlement-event discovery; the reader is implemented in the SDK and does not change these contracts.

## Release sequence

The steps are in [Releasing](docs/releases.md#releasing). After the SDK release, bump the remaining client pins;
the node and the site do not receive automatic pin pull requests.

## Release-owner checks

- `ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL` is present, so that `ci` runs the fork deployment check; without an archive
  endpoint that check is skipped.
- The signed `deployments/evm/arbitrum-sepolia.json` passes the manifest, signature and reusable-registry checks.
- After deployment, the factory address, `cashier()`, `implementation()` and `implementationCodeHash()` match the
  manifest.
- The tag `contracts-testnet-2026.12.31` and the GitHub Release are published on the release commit.
