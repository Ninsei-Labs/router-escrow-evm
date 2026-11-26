# Fe differential model

This directory is a **test-only** second implementation of three pieces of the Solidity contracts:

- `OrderQuote` — the EIP-712 domain, struct hash and recovery rule;
- `NinseiFeeVault` — per-recipient credit and withdrawal;
- `NinseiEscrow` — the standalone settlement state machine.

It is not a product contract and must not be deployed. The deployed escrow remains the Solidity implementation in
`NinseiEscrow.sol`; its factory, clone, registry and `onlyClone` wiring are deliberately out of scope here.

## Why the model exists

The Fe model is written from the same specification, not by translating Solidity line by line. `test/FeDifferential.t.sol`
runs the same quote, clock, sender and calldata against a Solidity clone and the Fe model, then compares:

- `status()` and the revealed half;
- the payouts, the claim tip and the locker's refund;
- the fee credited to the vault;
- the exact named refusals for the window and half checks.

A divergence is a signal to read both sides; it is not automatically a Solidity bug, because the Fe compiler is also
new.

## Scope and deliberate differences

- The Fe escrow is deployed standalone. It has no clone guard and no factory; the test supplies the Solidity factory
  address as the EIP-712 verifying contract and the vault address that the Solidity factory would expose.
- The Fe constructor takes three tuples (`FeTermsA`, `FeTermsB`, `FeBirth`) rather than 28 flat arguments. Fe 26.7's
  constructor ABI decoder fails with `MissingBody` above a 16-field tuple; the tuple contents and their order are the
  same quote fields.
- The Fe model stores the conditions. The Solidity clone reads them from its runtime code. Storage layout and the
  `OrderTerms.escrow` field naturally differ; the differential checks do not compare those two values.
- The Fe compiler targets Osaka. The differential test therefore runs with `--evm-version cancun` on Foundry's EVM; the
  production Solidity target stays `paris`.
- The test is skipped in the normal suite unless `FE_DIFFERENTIAL=true`, because it needs Fe artifacts and a newer EVM
  hardfork than the production profile.

## Run it

Install Fe 26.7.0 and Foundry, then:

```bash
tools/check-fe-differential.sh
```

The script builds `fe/`, then runs only `test/FeDifferential.t.sol` with `FE_DIFFERENTIAL=true` and
`--evm-version cancun`. Generated artifacts live in `fe/out/` and are ignored by git.

## Mutation checks

`tools/check-fe-mutations.sh` mutates the Fe model one change at a time and requires the differential suite to
fail:

- `claim` ignores the `ready` mark;
- `refund` ignores the `ready` mark;
- the sell payout drops the fee.

The script restores `fe/src/lib.fe` on exit. It is a harness check, not part of the production gate.

The Fe source is pinned to the compiler line that was tested. A Fe compiler change can move bytecode and behavior;
rebuild and rerun the differential suite before changing the pin.
