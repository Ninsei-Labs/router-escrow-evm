# Contract checks and test campaigns

## Tests

```bash
forge test                                                # the unit suite plus a short invariant campaign
forge test --match-path test/NinseiEscrow.t.sol           # the escrow's unit tests alone
node tools/check-fingerprint.mjs --teeth                  # the listed sources are the ones on disk
```

See the [testing standard](TESTING.md) and [source fingerprint](../fingerprint/README.md). Run commands from the repository root.

### Deep fuzzing: a short gate and a manual long campaign

`test/fuzz/EscrowFuzzHarness.sol` is the state machine: one funded BUY order, the provider as the claimer, and
the real factory, clone and cashier behind it. It exposes `markReady`, `claim`, `refund`, `decline` and the
stray-ETH rescue as actions; each timed action warps to a time the fuzzer chooses (-2 to +2 seconds around
`readyBy` and `t1`, inside the early window, or a day after `t1`). It checks that every mark, claim, refund and
decline succeeds exactly when the order's state and the clock allow it, that outcomes are exclusive, a closed order
is empty, the tip fits the payout, ETH is conserved, the fee is credited only on a claim, the provider is paid
once, a refund makes the locker whole, the BadTerms action reaches `BadTerms`, and the read surface executes.
`test/fuzz/MultiOrderFuzzHarness.sol` puts three orders under one factory and one cashier with the same time choice
and window check; the first order's fee recipient re-enters `withdraw`, and each recipient's credit plus the ETH it
holds must equal the fees of its claimed orders. Both are driven by Foundry's invariant engine in every
`forge test` (32 runs, depth 32), by a 60-second Echidna and Medusa campaign on every contract change, and by the
manual **deep fuzz** workflow for a longer search.

```bash
# local Echidna
echidna test/fuzz/EscrowFuzzHarness.sol --contract EscrowFuzzHarness --config echidna.yaml --timeout 300
echidna test/fuzz/MultiOrderFuzzHarness.sol --contract MultiOrderFuzzHarness --config echidna.yaml --timeout 300
# local Medusa
medusa fuzz --config medusa.json --timeout 300
medusa fuzz --config medusa-multi.json --timeout 300
```

Actions → **deep fuzz** → Run workflow, with `tool` (`both`, `medusa` or `echidna`) and campaign seconds. The
long workflow is manual on purpose: it belongs before a release or after a money-path change. The short campaign
in CI is the regression signal; reports and corpora from the manual run are uploaded as artifacts.

### Factory and vault invariants

[`BirthFuzzHarness`](../test/fuzz/BirthFuzzHarness.sol) exercises creation, revocation and retries against the
factory and registry. [`VaultFuzzHarness`](../test/fuzz/VaultFuzzHarness.sol) checks deposits, withdrawals and
forced ETH against each recipient's credit. Both run in the invariant suite.

### Separate checks

The [deployment fork test](../test/DeploymentFork.t.sol) needs `ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL`.
Run `tools/check-fe-differential.sh` with Fe 26.7.0 for the [differential tests](../test/FeDifferential.t.sol).

## Unit tests

What is covered: the order conditions (a zero commitment, zero points including the view point,
`claimer == locker`, a zero amount, coinciding and swapped deadlines - all rejected), the exact deposit amount,
the ban on a second deposit, `markReady` only by the depositor and only in their own window, **`markReady` before the money is deposited**,
`claim` with the right/wrong half, `claim` without `ready` (refused one second before `readyBy`, paid **exactly at
`readyBy`**), the unmarked early `refund` closing **exactly at `readyBy`**, `claim` after `t1` and **exactly at `t1`**,
`refund` before `readyBy` while unmarked, refused after a mark or from `readyBy` until `t1`, and open again
at `t1` (by anyone with the locker's half, but the money goes to the `locker`, not the caller), **the claimer's `decline` (the whole balance, the fee included, back to the `locker`, no half
revealed, forbidden once `ready` is set - the node's own rule is its recorded payout txid, never a search of the
wallet)**, the impossibility of a second withdrawal, reentry (`ReentrantClaimer`, and a fee recipient that
re-enters `withdraw` and must take only its own credit), a recipient that
refuses to accept ETH, **a deposit into an already closed order is rejected**, address prediction by the
factory, the stability of `termsHash`, and nine rescue checks: a refusal on an open order (ETH and
tokens), ETH and tokens going to the `locker` after `claim` and after `refund`, "nothing to rescue", an address without code
and `address(0)` for a token, a lying token (`transfer` returned `false`) and a token without `transfer`, plus the
fee: `amount + fee` at creation (and a refusal on `amount` without the fee), the recipient receiving exactly `fee`,
the claimer exactly `amount`, the refund returning `amount + fee` IN FULL, `rescueStrayEth` not giving the fee
to the depositor, the factory rejecting a rate above the cap, and the signed `fee` rounding down (333,333 wei at
30 bps is 999 wei) and refused with `BadFee` when it disagrees with the rate or has no recipient, with the full
`amount + fee` deposited so that no other check can refuse first.

The tokens for these checks are declared **in the test file itself** (`TestToken`, `LyingToken`,
`TokenWithoutTransfer`) - like the cheat codes, without external libraries.

## Recorded control experiment

**A control experiment** (a project rule: a guard counts as verified only if there is a run
that breaks it). The mutants were run on **copies** of the contract in a temporary directory (`forge 1.10.1`,
`test/NinseiEscrow.t.sol`); not a single copy entered the tree; the control run of the unmodified copy is
`110 passed; 0 failed`:

| broken in the copy | run | failing tests |
|---|---|---|
| removed `if (!claimed && !refunded) revert NotClosed();` in `rescueStrayEth` | `109 passed; 1 failed` | `testRescueRefusedWhileOrderIsOpen` |
| removed the same in `rescueToken` | `109 passed; 1 failed` | `testTokenRescueRefusedWhileOrderIsOpen` |
| removed it in **both** paths at once | `108 passed; 2 failed` | both tests above |
| removed the `token.code.length` check | `109 passed; 1 failed` | `testTokenRescueRejectsNonToken` |
| removed the `false` check on the token's answer | `109 passed; 1 failed` | `testTokenRescueRefusesLyingToken` |
| removed the `code.length` check **and** the precompiled `0x02` case | `110 passed; 0 failed` | **the mutant survived** - which proves the `0x02` case in the test carries weight |

The last row is not a defect but a measurement: without the code check, the address of a precompiled contract
(SHA-256 answers with 32 bytes while having no code at all) would pass as a "token", and only that check in the test
tells a working guard from its absence. Earlier mutants (the removed `NotFunded` in `markReady`, a narrowed
`claim` window, the removed `AlreadyFunded`) were run earlier.
