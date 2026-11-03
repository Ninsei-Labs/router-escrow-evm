# The contracts: the escrow of a single deal

A Foundry project with no dependencies: no `forge-std`, no
submodule, no `lib/` - the tests declare the cheat codes they need themselves (see `test/NinseiEscrow.t.sol`).

```
NinseiEscrow.sol          one contract = one order: markReady -> claim(bytes32) | refund(bytes32),
                           plus two rescues of surplus after closing: rescueStrayEth() | rescueToken(address).
                           At birth it VERIFIES THE SIGNED QUOTE, takes the registry and the fee FROM THE ORDER
                           CONDITIONS; it holds the required deposit (buy: amount + fee, sell: amount) and on
                           claim pays the claimer while CREDITING the fee to the cashier (NinseiFeeVault).
OrderQuote.sol             the signed quote format v10 in Solidity (EIP-712): digest and recovery,
                           the same field set and domain as in rfq/lib/quoteEip712Spec.mjs and sdk/src/.
NinseiFeeVault.sol        the fee cashier: WITHOUT an owner, credited PER RECIPIENT (depositFor/withdraw).
                           The fee cannot be sent immediately - a recipient without receive() would break the
                           claim (doc 52 §13); here the fee is credited and the recipient withdraws it themselves.
NinseiMakerRegistry.sol   the maker registry: it answers WHOSE quote key this is (providerOf); delegated
                           keys, instant revocation, a cap of 8; no owner and no stake (#77).
NinseiEscrowFactory.sol   deploys the escrow at a predictable address (CREATE2) + predict(), the OrderCreated event.
                           It does NOT mint its own cashier; it has NO fee settings - the rate and the recipient are in
                           the signed order conditions, and the registry is an order parameter, not a setting.
test/NinseiEscrow.t.sol   escrow tests: quote/registry/fee (both directions)/cashier, the #88 windows,
                           boundaries, reentry, rescuing surplus (ETH and tokens), the signature vector
test/NinseiMakerRegistry.t.sol  registry tests: delegation, revocation, the key cap, rights
foundry.toml               src = ".", solc 0.8.38, evm paris (the Arbitrum One opcode set), via_ir
```

## What the contract does

One side deposits **native ETH**, the other takes it by presenting **their half** of the Monero spend key.
The half becomes public in the process - and that is exactly what ties the deal to the Monero leg: from the
two halves the sides assemble the key to the shared address (`.hermes/docs/27-half-release-by-settlement.md`).

| Function | Who | When | Result |
|---|---|---|---|
| `fund()` (`:238-244`) | only the `locker`, exactly `amount + fee` | once and **only while the order is open** | the order is funded; it emits no event |
| `markReady()` (`:249-261`) | only the `locker` | on a funded order, only before `readyBy`, once | the "I see the XMR" flag: without it `claim` is forbidden |
| `claim(halfClaimer)` (`:263-292`) | anyone, with the claimer's half | with `ready`, before `t1` | the payout goes to the `claimer` less the signed `claimTip`, which goes to the sender when it is not the claimer; `fee` to the fee recipient, and the half is published (`HalfRevealed`) |
| `refund(halfLocker)` (`:294-325`) | anyone, **with the depositor's half** | from `t1` | `amount + fee` are returned to the `locker`, the half is published (`HalfRevealed`) |
| `rescueStrayEth()` (`:327-362`) | anyone | **only after the order is closed** | ETH that arrived outside the usual paths goes to the `locker`; it does NOT touch the fee |
| `rescueToken(address)` (`:364-395`) | anyone | **only after the order is closed** | the same for an ERC-20, the recipient is also the `locker` |
| `status()` (`:406-408`) | all | always | funded, claimed, refunded, balance - in one call |
| `termsHash()` (`:397-404`) | all | always | one conditions identifier for both sides, together with `fee`, the recipient and `claimTip` |

The roles are symmetric: in a buy the user deposits XMR and the maker takes it; in a sell it is the other way
round. The contract does not know about this: there is a `locker` (deposited) and a `claimer` (took by half).
The reverse direction is covered by a test with swapped roles; it needs no separate contract.

**The contract has four events.** `HalfRevealed(bytes32 half, bool byClaimer)` (`:115`), `OrderTerms(...)`
(`:117-123`), `Ready(address indexed by)` (`:125`) and `StrayRescued(address indexed token,
address indexed to, uint256 amount)` (`:129`) - one event for both rescue paths: `token == address(0)`
means native ETH, otherwise it is a token address. From `HalfRevealed` both a claim and a refund are visible
(the `byClaimer` flag). Only `fund()` is treated separately: it emits nothing, while creation with money in
one transaction gives `Ready(address(0))` (`:194`) - "Ready with zero" means "the money is deposited", not
"readiness". For an indexer this is a trap, and the state is read by a `status()` call anyway.

## What is not here - and that is the point

No owner, no admin functions, no upgrade, no proxy, no oracle, no pause, no way to take the money "by
decision". The fee EXISTS, but it is not a function or a setting: it is two immutable fields set by the
factory when the order is created (see the fee section below). The two rescue functions (`rescueStrayEth`, `rescueToken`) are **not an
exception to that rule**: they pay to exactly one address fixed in the constructor
(`locker`), only after the order is closed, and only what ended up on the contract **besides** the usual
paths. Neither of them can be aimed at a foreign address or at an open order - that is pinned
by the tests (see below).

Only **native ETH** in settlement, no ERC-20: a token issuer can freeze the contract or the recipient's
address after the half is revealed, while fee-on-transfer/rebasing tokens break exact amount accounting - and
an inaccuracy after the half is revealed is irreversible. A token is exchanged for ETH **before** the escrow (in the same
transaction). Tokens that accidentally end up on the escrow are **not accounted for** by the contract and it never moves
them itself: they can only be returned to the depositor with `rescueToken` after closing.

## The fee: immutable, but a fee

Since 2026-09-27 the escrow withholds the NinseiSwap fee. The shape was chosen so that **atomicity does not suffer
and a failed deal costs nothing**: the escrow takes `amount + fee`, `claim()` gives `amount`
to the claimer and `fee` to the fee recipient, `refund()` returns EVERYTHING to the depositor. The fee is taken from the side
that deposits ETH - the user in a buy of XMR, the provider node in a sell of XMR; in both
cases it is the same `locker`.

| What | Where | How it is set |
|---|---|---|
| the rate in basis points | the escrow, `feeBps` FROM THE ORDER CONDITIONS | signed in the quote; the cap `MAX_FEE_BPS = 200` (2%) is the ONLY constant, in the escrow |
| the recipient | the escrow, `feeRecipient` FROM THE ORDER CONDITIONS | signed in the quote; it is credited to them in the cashier |
| the value in wei | the escrow, `fee` FROM THE ORDER CONDITIONS | `amount * feeBps / 10000`, rounded DOWN; checked against the formula at birth |
| the maker registry | the escrow, `registry` FROM THE ORDER CONDITIONS | part of `termsHash`; `providerOf(quoteKey)` is checked against the provider |
| the cashier address | the factory, `feeVault()` | the factory mints it itself; the user does not choose it |

Why `claim` rather than funding: in the "take at once" variant (`msg.value == amount + fee`, the fee ours
immediately) a failed swap would cost the depositor 0.3% for nothing, and the refund would give back only `amount`.
Here funding and settlement are the same single transaction that moves the ETH, so atomicity is preserved and the
fee is withheld only for a completed deal.

Why the FACTORY sets the recipient rather than the order creator: `createOrder` is called by anyone, and with a
recipient parameter the fee could be zeroed with a single order. The property "no owner and no admin functions"
is preserved: the fields are immutable and change only together with a new factory deployment.

**The fee is part of the conditions digest** (`termsHash`): both sides sign the same value, so it cannot be slipped in
after signing. Hence the control too: `fee` and `feeRecipient` are read from the chain together with the rest of the
order state (`rfq/chainOrder.mjs`).

**`rescueStrayEth()` no longer sweeps away the fee.** Before this change it took ANY surplus balance and gave it
to the depositor, that is, on a closed order it would have gifted them the withheld fee. Now the fee is subtracted from
what counts as "surplus": the depositor receives only what arrived besides the usual paths. The rule
"rescue functions pay only the `locker` and only after closing" is unchanged.

## There are two deadlines, and the windows do not overlap

* `readyBy` - before it the `locker` marks `ready` ("I see the XMR"). This is a **flag, not a money path**: it pays
  nothing. A false mark harms whoever set it.
* `t1` - before it `claim` is allowed and **only with `ready` set**; from `t1` `claim` is forbidden, while
  `refund` is open to whoever presents the `locker`'s half.

The constructor requires `t1 > readyBy` (`:171`), so the `claim` and `refund` windows do not overlap by a single
second: the "who got there first" race of the previous scheme (`t0`/`t1`) is gone.

Without a mark after `readyBy` **the refund is open immediately** (decision of 2026-09-30; there used to be a dead zone here):
`claim` will not go through (`NotReady`), and
`refund` will not either (`TooEarly`). This is not an oversight but the price of the protection: the contract cannot
see Monero, so the right to claim is opened not by time but by the depositor's confirmation - otherwise the claimer could take the ETH
without sending a single atom of XMR (`.hermes/docs/27-half-release-by-settlement.md`).

## Rescuing surplus: why only after closing and why always to the depositor

Money can end up on the escrow **beyond the usual paths**: a forced transfer bypassing `fund`
(another contract's `selfdestruct`), an accidental ETH transfer, a token transfer straight to the escrow address.
The contract has no `receive()`/`fallback()`, so a regular ETH transfer cannot be sent there - but
ways to bypass the usual path exist, and previously such money stayed on the contract "forever".

**The guard is the same in both paths:** `if (!claimed && !refunded) revert NotClosed();` (`:278`,
`:315`). While the order is open, money is moved by exactly two paths - `claim` and `refund` - and each of them
publishes a half. What was deposited cannot be taken outside them: otherwise the depositor would get the ETH back and still
present their half for the XMR, while `refund` also publishes the depositor's half - without that publication
the Monero leg loses the guarantee that the depositor will get their XMR. The test `testRescueRefusedWhileOrderIsOpen`
checks that "robbing the claimer" fails: while the order is open and `ready` is set, surplus ETH
goes to the claimer together with the whole amount of their settlement.

**The caller does not choose the recipient.** In both functions the recipient is hard-wired - `locker`, the one who deposited
ETH. Neither has a destination-address parameter, so the caller cannot redirect someone else's money.
Anyone may call (like `refund`) - for the same reason: otherwise the one who is owed could be
frozen simply by not calling the function.

**The customer's policy: both ETH and tokens go to the DEPOSITOR.** After `claim` the ETH has already gone to the claimer,
so whatever accidentally ended up here goes to the `locker`; after `refund` - all the more so. For tokens this
means that **tokens sent by a third party go to the ETH depositor, not to the sender**: ERC-20 does not
report who transferred the funds, so "return to whoever sent them" is something the contract cannot know - this is a
limitation of the standard, not an oversight. Both outcomes are pinned by tests
(`testRescueAfterClaimGoesToLocker`, `testRescueAfterRefundGoesToLocker`,
`testTokenRescueAfterCloseGoesToLocker`).

**The token path checks the answers, otherwise an error would look like success.** An address without code or `address(0)`
- `BadToken` (a typo in the address must not look like success); the balance is read with `staticcall`
(`balanceOf(address)` = `0x70a08231`) and must be exactly one word, otherwise also `BadToken`; zero -
`NothingToRescue`; the transfer goes through `call` (`transfer(address,uint256)` = `0xa9059cbb`), and **`false` in
the answer is a refusal** (`TransferFailed`), while an empty answer is not a refusal (that is how tokens that do not return
`bool` behave). The calls are low-level deliberately: the contract has zero external dependencies, and there is nothing to
declare an `interface IERC20` with - it was exactly on invented interfaces that the audit caught errors elsewhere.

**Reentry needs no separate protection and has none.** The rescue functions do not change the order
state at all, the recipient is hard-wired, and the amount (the ETH or token balance) was read before the transfer: by the time of
reentry there is nothing left to transfer (`NothingToRescue`), and in the token path - even more so. The contract has no
`nonReentrant` modifier, and here it is not needed on the merits, rather than "not added yet".

## Honest limitations - named by the code, not hidden

* **The contract cannot see Monero.** "The second side has locked XMR" is unverifiable for it; there is no oracle here
  and there will not be. The tie of the half to the address is confirmed by a DLEQ proof computed by the side
  that carries the risk, **before** acting (docs 20 §12, 27 §10, 28); the contract is not an arbiter of the half's
  correctness but a machine of immutable rules.
* **`refund` requires the depositor's half.** "Anyone" means "anyone with the half": the watchtower does not have it
  and must not, so the watchtower can see the window open, but only the owner of the half can sign the refund
  (`.hermes/docs/24-watchtower.md` §1).
* **A recipient that does not accept ETH halts settlement.** The transfer is a regular `call` with an
  `ok` check (`:242-243`, `:260-261`); there is no pull scheme. For a smart wallet the requirement "must be able to accept ETH"
  must be checked before creating the order. Covered by `testRefusingRecipientStopsClaim`.
* **The rescue functions are a last resort, not a working path.** While the order is open they do not help
  at all (by design), and `rescueStrayEth` with no surplus and `rescueToken` with no tokens refuse
  (`NothingToRescue`). If an order **never** closes, the surplus stays on the contract: an order can be closed
  only by `claim`/`refund`, and `refund` requires the depositor's half.
* **`termsHash` does not cover the depositor's view point** (`edViewPointLocker`, `:91`): it is not in the formula
  (`:344-348`), although the field is part of the order and affects the Monero address. Whoever relies only on
  `termsHash` does not check this field - it must be compared separately. Awaiting a decision on the contract.
* **The contract has no upper bounds:** any amount, deadlines in the past are allowed. The client holds them
  (`www/js/evm/escrow.js:orderTerms`, pre-sign guards); the contract protects the money, but not against a
  foolish order.

**Fixed (it was a hole found by the audit).** `fund()` (`:206-212`) used to look only at `funded` and
not notice `claimed`/`refunded`, while `refund()` does not require `funded`. That pair was enough to deposit ETH into an already
closed order: a refund on an unfunded order closed it ("a refund of zero"), after which a deposit was accepted - and the money was **locked**,
because `claim` and `refund` were rejected by the `AlreadyClosed` flag, and `ready` is not set on a closed order.
Now `fund` rejects a closed order (`:208`), and the state check comes before the amount check, so the reason is named precisely (`AlreadyClosed`, not
`WrongAmount`). The behaviour is pinned by `testFundRefusesClosedOrder`, and the fix requires a redeploy.

## Tests

```bash
forge test --root mvp/contracts      # 118 tests: the unit suite plus a short invariant campaign
npm run test:contracts               # the same via npm
npm test                             # will run this too, if forge is in PATH
```

### Deep fuzzing: a short gate and a manual long campaign

`test/fuzz/EscrowFuzzHarness.sol` is the state machine: one funded BUY order, the provider as the claimer, and
the real factory, clone and cashier behind it. It exposes `markReady`, `claim`, `refund`, `decline` and the
stray-ETH rescue as actions, and checks eight properties: outcomes are exclusive, a closed order is empty, the
tip fits the payout, ETH is conserved, the fee is credited only on a claim, the provider is paid once, a
refund makes the locker whole, and the read surface executes. The same contract is driven by Foundry's invariant
engine in every `forge test` (32 runs, depth 32), by a 60-second Echidna and Medusa campaign on every contract
change, and by the manual **deep fuzz** workflow for a longer search.

```bash
# local Echidna
echidna test/fuzz/EscrowFuzzHarness.sol --contract EscrowFuzzHarness --config echidna.yaml --timeout 300
# local Medusa
medusa fuzz --config medusa.json --timeout 300
```

Actions → **deep fuzz** → Run workflow, with `tool` (`both`, `medusa` or `echidna`) and campaign seconds. The
long workflow is manual on purpose: it belongs before a release or after a money-path change. The short campaign
in CI is the regression signal; reports and corpora from the manual run are uploaded as artifacts.


What is covered: the order conditions (a zero commitment, zero points including the view point,
`claimer == locker`, a zero amount, coinciding and swapped deadlines - all rejected), the exact deposit amount,
the ban on a second deposit, `markReady` only by the depositor and only in their own window, **`markReady` before the money is deposited**,
`claim` with the right/wrong half, `claim` without `ready`, `claim` after `t1` and **exactly at `t1`**,
`refund` before `t1` (by nobody, including the depositor) and after `t1` (by anyone, but the money goes to the `locker`,
not the caller), **the claimer's `decline` (the whole balance, the fee included, back to the `locker`, no half
revealed, forbidden once `ready` is set - the node's own rule is its recorded payout txid, never a search of the
wallet)**, the impossibility of a second withdrawal, reentry (`ReentrantClaimer`), a recipient that
refuses to accept ETH, **a deposit into an already closed order is rejected**, address prediction by the
factory, the stability of `termsHash`, and nine rescue checks: a refusal on an open order (ETH and
tokens), ETH and tokens going to the `locker` after `claim` and after `refund`, "nothing to rescue", an address without code
and `address(0)` for a token, a lying token (`transfer` returned `false`) and a token without `transfer`, plus the
fee: `amount + fee` in `fund` (and a refusal on `amount` without the fee), the recipient receiving exactly `fee`,
the claimer exactly `amount`, the refund returning `amount + fee` IN FULL, `rescueStrayEth` not giving the fee
to the depositor, the factory rejecting a rate above the cap, `feeFor` rounding down and matching the order's `fee`.

The tokens for these checks are declared **in the test file itself** (`TestToken`, `LyingToken`,
`TokenWithoutTransfer`) - like the cheat codes, without external libraries.

**A control experiment** (a project rule: a guard counts as verified only if there is a run
that breaks it). The mutants were run on **copies** of the contract in a temporary directory (`forge 1.8.1`); not a single
copy entered the tree; the control run of the unmodified copy is `33 passed; 0 failed`:

| broken in the copy | run | failing tests |
|---|---|---|
| removed `if (!claimed && !refunded) revert NotClosed();` in `rescueStrayEth` (`:278`) | `32 passed; 1 failed` | `testRescueRefusedWhileOrderIsOpen` |
| removed the same in `rescueToken` (`:315`) | `32 passed; 1 failed` | `testTokenRescueRefusedWhileOrderIsOpen` |
| removed it in **both** paths at once | `31 passed; 2 failed` | both tests above |
| removed `if (claimed || refunded) revert AlreadyClosed();` in `fund` (`:208`) | `32 passed; 1 failed` | `testFundRefusesClosedOrder` |
| removed the `token.code.length` check (`:320`) | `32 passed; 1 failed` | `testTokenRescueRejectsNonToken` |
| removed the `false` check on the token's answer (`:336-337`) | `32 passed; 1 failed` | `testTokenRescueRefusesLyingToken` |
| removed the `code.length` check **and** the precompiled `0x02` case | `33 passed; 0 failed` | **the mutant survived** - which proves the `0x02` case in the test carries weight |

The last row is not a defect but a measurement: without the code check, the address of a precompiled contract
(SHA-256 answers with 32 bytes while having no code at all) would pass as a "token", and only that check in the test
tells a working guard from its absence. Earlier mutants (the removed `NotFunded` in `markReady`, a narrowed
`claim` window, the removed `AlreadyFunded`) were run earlier and recorded in `.hermes/docs/13-escrow-contract.md`.

## The deployment order: what counts as success

0. **The fee is set AT DEPLOYMENT, not after.** The script reads `FEE_RECIPIENT` (mandatory) and `FEE_BPS`
   (default 30 = 0.30%) from the environment:

   ```bash
   PRIVATE_KEY=... FEE_RECIPIENT=0x... FEE_BPS=30 forge script mvp/contracts/script/Deploy.s.sol \
     --rpc-url <rpc> --broadcast
   ```

   Without `FEE_RECIPIENT` the deployment will not proceed at all (the variable is read strictly; an empty address is not substituted).
   The rate or the wallet cannot be changed after deployment by any means: the factory and the escrow have no owner. Changing the
   rate means a new factory deployment and a migration, so a typo is caught here.
   REPLACED 2026-09-27 for the router: its rate is MUTABLE (`setFee`, same cap), and there are two roles -
   the owner (`FEE_OWNER`) and the cashier withdrawer (`FEE_WITHDRAWER`). They MAY coincide (the contract does not
   forbid it), but different is better: the cashier is withdrawn from regularly, so its key is inevitably hot.
   The immutable factory remains an option: `DEPLOY_IMMUTABLE_FACTORY=1`.
1. `npm run admin:deploy-contract` - first a dry run, then `--broadcast`. The tool itself refuses if the
   tree is not on `main`, `main` is behind `origin/main`, or there are uncommitted changes in `mvp/contracts`
   (a deliberate bypass is `--any-branch`, and it is printed as a warning).
2. After sending - `npm run check:deployed` (for a specific commit use `--ref=<commit>`): it compares the code on
   the chain with the tree's build and returns 0 only if it is the same code (a difference exactly in the build's metadata
   signature is allowed with an explicit caveat), otherwise - 1 and "A DIFFERENT CODE IS DEPLOYED".
3. A deployment is declared successful only with the output of `check:deployed` in hand: from which commit the
   code on the chain was built is not something the tool determines - it answers only the question "does it match the build here".

## Releasing: a tag deploys, a PR records the addresses

A GitHub Release is the trigger. The tag decides the network:

| Tag | Network | Environment |
| --- | --- | --- |
| `contracts-testnet-*` | Arbitrum Sepolia (421614) | `contracts-testnet` |
| `contracts-mainnet-*` | Arbitrum One (42161) | `contracts-mainnet` |

Any other tag is ignored by the workflow. The tag must point at a commit that is already on `main`; the prepare
job refuses anything else. The release does not skip the gate: `security` runs first, and the environment can
require reviewers. The factory and the escrow have no owner, so the approval is the last human stop.

After a broadcast the workflow writes `deployments/<chainId>.json` and opens a pull request against `main` with it.
The manifest carries the tag, commit, compiler, factory, cashier, registry, implementation, implementation code
hash and transaction hashes. It is the source of truth for the node and the clients; addresses are not copied by
hand. The PR is opened with `DEPLOY_PR_TOKEN` when that secret exists, because a PR created with `github.token`
does not trigger its own checks. Add the secret with `contents: write` and `pull-requests: write`.

A manual `workflow_dispatch` still works for a dry run and for a hand-driven deployment; it produces the artifact
but not the manifest PR. Set `broadcast: true` and type `deploy-<network>` to send transactions.

## What is next

1. **DONE 27.09.2026:** the router with the fee was deployed (`0x9f856cd9c14fd9493961473b804039b09a4012ef`,
   height 313597131, rate 30 bps), the source was published on Arbiscan. `termsHash` with the view point
   (`edViewPointLocker`) is on the chain too: the deployed-code comparison said "matches fully" on the `main` build.
   The procedure - `.hermes/docs/52-fee-router.md`, section 9.
2. **DEPLOYED 30.09.2026:** `0xEa619bDC78989627093B7830990367B2ECE52CE5`, height 314309038,
   transaction `0x07ddb118c16639785d0055cfb5e28457f33f0c1e8323ea37d421c8abdfcec767`, code 8143 bytes,
   keccak256 `0xccea61496fbaf66a668a08d0ee8566b61dbed0746038e3382a75d897f747bc5e`. All three changes were made:
   `fund()` and `createOrder` were removed, the rate cap was lowered to 300 bps (3%), and the `NotClaimer` declaration was removed.
   Verified by reading the chain: `MAX_FEE_BPS()` = 300, `feeBps()` = 30, there are NO selectors for `fund()` and
   `createOrder` in the code, while `createOrderAndFund` and `claim` are present. Analysis - `.hermes/docs/55-redeploy-pending.md`.
3. **DEPLOYED 30.09.2026 (a second deployment):** `0xaEB1c0455C76551dcEb2E6B1245B65F0458b0aE8`, height 314323871,
   transaction `0x7a88c0249867b76b11c6cb678e6092fdc19404b51540a64c5fd03f5a32f74826`, code 8223 bytes, keccak256 `0x90f26f641b48a2a630463195d4429b0818d29187563e09711a40811fcf08a0ba`. An **early refund in the dead zone** was added:
   if there is no mark, `refund` is allowed right after `readyBy`. Verified by reading: `check:deployed` at that
   address answers "the code on the chain is this build", that is, the early refund IS ON THE CHAIN. The previous router
   `0xEa619bDC78989627093B7830990367B2ECE52CE5` (height 314309038) was withdrawn. Analysis - `.hermes/docs/55-redeploy-pending.md`.
4. **Tests for branches that no longer exist:** the item about "sending the whole balance" is closed by construction -
   the order is born with exactly `amount + fee`, there are no other deposit paths, and a forced transfer is
   covered by a rescue test on an open order.
5. An adaptor signature in settlement (`.hermes/docs/28-adaptor-note.md`): a garbage half would stop
   settling at all. No decision has been made, there is no code - and it is an OPTION, not a requirement: without it the protection
   rests on the pre-sign checks.

6. **PENDING THE NEXT REDEPLOY - NOT ON CHAIN YET.** `createOrderAndFundByDepositor` was removed from the
   factory. The same redeploy also carries the signed depositor fields: `commitHalfLocker`, `edPointLocker` and
   `edViewPointLocker` are now part of the order quote, and `createOrderAndFund`/`predict` no longer take them as
   separate arguments. One signed quote names exactly one escrow. With it, one address could pay while the refund went to another (`locker`) - a hop between two
   addresses that analytics vendors read as a mixing method - and the path bypassed the node's denylist check
   at firm-quote time, which looks at the `locker` of the signed request. `createOrderAndFund` is left as it is:
   there the payer and the refund recipient are always the same address (`msg.sender`). The same redeploy
   carries the escrow's new `decline` (section "Tests"): the claimer may close an open order while no XMR has
   gone out, and the whole balance returns to the `locker`. THE NODE KNOWS THIS FROM ITS OWN RECORD: it writes the
   txid of its payout together with the signed transaction before relaying and afterwards looks up exactly that
   txid. No record means no payout was made, and a recorded txid the wallet does not know means neither a decline
   nor a payment until that same transaction is re-broadcast. A search of the wallet by the deal's Monero address
   is NOT this rule: a reused address would let a payout for an older deal be mistaken for this one.
