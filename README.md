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
                           the same field set and domain as `src/quoteEip712.mjs` in the node and in the SDK.
NinseiFeeVault.sol        the fee cashier: WITHOUT an owner, credited PER RECIPIENT (depositFor/withdraw/withdrawTo).
                           The fee cannot be sent immediately - a recipient without receive() would break the
                           claim; here the fee is credited and the recipient withdraws it themselves.
NinseiMakerRegistry.sol   the maker registry: it answers WHOSE quote key this is (providerOf); delegated
                           keys, instant revocation, a cap of 8; no owner and no stake.
NinseiEscrowFactory.sol   deploys the escrow at a predictable address (CREATE2) + predict(), the OrderCreated event,
                           and ONE NinseiFeeVault in its constructor. The vault is exposed as `cashier()`; every
                           escrow requires the quote's cashier to equal it. It has NO fee settings - the rate and
                           the recipient are in the signed order conditions, and the registry is an order parameter.
test/NinseiEscrow.t.sol   escrow tests: quote/registry/fee (both directions)/cashier, the two windows,
                           boundaries, reentry, rescuing surplus (ETH and tokens), the signature vector
test/NinseiMakerRegistry.t.sol  registry tests: delegation, revocation, the key cap, rights
foundry.toml               src = ".", solc 0.8.39, evm paris (the Arbitrum One opcode set), via_ir
```

## What the contract does

One side deposits **native ETH**, the other takes it by presenting **their half** of the Monero spend key.
The half becomes public in the process - and that is exactly what ties the deal to the Monero leg: from the
two halves the sides assemble the key to the shared address.

| Function | Who | When | Result |
|---|---|---|---|
| `markReady()` | only the `locker` | on a funded order, only before `readyBy`, once | the "I see the XMR" flag: without it `claim` before `readyBy` is forbidden |
| `claim(halfClaimer)` | anyone, with the claimer's half | before `t1`; before `readyBy` only with `ready` | the payout goes to the `claimer` less the signed `claimTip` (bounded by the payout itself), which goes to the sender when it is not the claimer; `fee` is credited to the cashier, and the half is published (`HalfRevealed`) |
| `refund(halfLocker)` | anyone, **with the depositor's half** | before `readyBy` while no mark is set, or from `t1` | the whole balance returns to the `locker`, the half is published (`HalfRevealed`) |
| `decline()` | only the `claimer` | while no `ready` mark is set and the order is open | the whole balance returns to the `locker`; no half is revealed |
| `rescueStrayEth()` | anyone | **only after the order is closed** | ETH that arrived outside the usual paths goes to the `locker`; it does NOT touch the fee |
| `rescueToken(address)` | anyone | **only after the order is closed** | the same for an ERC-20, the recipient is also the `locker` |
| `status()` | all | always | funded, claimed, refunded, balance - in one call |
| `termsHash()` | all | always | one conditions identifier for both sides, including the view point, `fee`, the recipient, `claimTip` and `xmrAmount` |

The roles are symmetric: in a buy the user deposits ETH and the maker takes it; in a sell it is the other way
round. Both follow one path: there is a `locker` (deposited) and a `claimer` (took by half), and the direction only
decides whether the fee is on top of the amount or inside it.
The reverse direction is covered by a test with swapped roles; it needs no separate contract.

**The contract has five events.** `HalfRevealed(bytes32 half, bool byClaimer)`, `OrderTerms(...)`,
`Ready(address indexed by)`, `Declined(address indexed claimer)` and
`StrayRescued(address indexed token, address indexed to, uint256 amount)` - one event for both rescue paths:
`token == address(0)` means native ETH, otherwise it is a token address. From `HalfRevealed` both a claim and
a refund are visible (the `byClaimer` flag); `Declined` is the claimer's third closing path and reveals no half.
Creation with money gives `Ready(address(0))` - "Ready with zero" means "the money is deposited", not
"readiness". For an indexer this is a trap, and the state is read by a `status()` call anyway.

### Recovery event interface

A recovery client may scan `HalfRevealed(bytes32,bool)`, `Ready(address)` and `Declined(address)` by topic over a
block range, without an address filter, and take the escrow from `log.address`. That is how the recovery page avoids
telling a public RPC which escrows belong to a visitor. The signatures, the indexed fields and the emitter are therefore
part of the compatibility surface:

- `HalfRevealed` has no indexed fields; its data is the half and the `byClaimer` flag;
- `Ready` and `Declined` index their single address in topic 1;
- a `Ready(address(0))` emitted while funding is a deposit marker, not a readiness mark;
- the event is emitted by the escrow clone, so `log.address` is the escrow address.

`testRecoveryEventInterfaceIsStable` pins these properties. A change to an event signature or its indexing is a
versioned contract change and must be coordinated with the SDK and the recovery page in the same release.

## What is not here - and that is the point

No owner, no admin functions, no upgrade, no proxy, no oracle, no pause, no way to take the money "by
decision". The fee EXISTS, but it is not a function or a setting: its rate, value and recipient are signed
order conditions, carried in the quote and checked at creation (see the fee section below). The two rescue functions (`rescueStrayEth`, `rescueToken`) are **not an
exception to that rule**: they pay to exactly one address fixed when the order is created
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
and a failed deal costs nothing**. The fee always comes out of the side that deposits ETH, the `locker`:
on a buy that is the user (deposit `amount + fee`, claimer receives `amount`); on a sell it is the provider
(deposit `amount`, claimer receives `amount - fee`). The `claim()` call credits `fee` to the fee recipient in
the cashier; `refund()` and `decline()` return the whole balance, fee included, to the `locker`.

| What | Where | How it is set |
|---|---|---|
| the rate in basis points | the escrow, `feeBps` FROM THE ORDER CONDITIONS | signed in the quote; the cap `MAX_FEE_BPS = 200` (2%) is the ONLY constant, in the escrow |
| the recipient | the escrow, `feeRecipient` FROM THE ORDER CONDITIONS | signed in the quote; it is credited to them in the cashier |
| the value in wei | the escrow, `fee` FROM THE ORDER CONDITIONS | `amount * feeBps / 10000`, rounded DOWN; checked against the formula at birth |
| the maker registry | the escrow, `registry` FROM THE ORDER CONDITIONS | part of `termsHash`; `providerOf(quoteKey)` is checked against the provider |
| the cashier address | the factory, `cashier()` | the factory deploys the one vault in its constructor; the quote names it, the escrow requires that exact address |

Why `claim` rather than funding: in the "take at once" variant (`msg.value == amount + fee`, the fee ours
immediately) a failed swap would cost the depositor 0.3% for nothing, and the refund would give back only `amount`.
Here funding and settlement are the same single transaction that moves the ETH, so atomicity is preserved and the
fee is withheld only for a completed deal.

Why the recipient comes from the SIGNED QUOTE: neither the factory nor the escrow holds a fee setting, so there is
nothing to administer and no owner who could change it. Whoever creates the order cannot alter the fee or its
recipient: the escrow recovers the maker's signature over the whole quote at birth, and another rate, value or
recipient is another quote that the maker did not sign. The contract does not judge WHO the recipient is: the SDK
compares it with the recipient the relay publishes before the client funds the order.

**The fee is part of the conditions digest** (`termsHash`): both sides sign the same value, so it cannot be slipped in
after signing. `fee` and `feeRecipient` are also readable from the chain together with the rest of the order.

**The claim tip is a gas gift, not a second fee.** The signed `claimTip` follows the claim gas price, not the sale
size: the contract accepts any tip that fits in the payout (`amount` on a buy, `amount - fee` on a sell), without a
share cap. The SDK caps it at twice its estimate of the claim gas. A dead fee recipient (the escrow itself, the
cashier or the factory) is refused at birth, and `NinseiFeeVault.withdrawTo(to)` lets a credited recipient that
cannot receive ETH at its own address name a payable destination. The vault itself cannot be a recipient; forced
ETH stays in the vault and is not part of any recipient's credit.

**`rescueStrayEth()` does not touch the fee.** The fee is credited in `claim()`; after a claim or refund the
escrow's ordinary balance is zero. This function returns any balance that arrived separately to the `locker`,
without splitting it and without subtracting a fee. The rule "rescue functions pay only the `locker` and only
after closing" is unchanged.

## There are two deadlines, and the windows do not overlap

* `readyBy` - before it the `locker` marks `ready` ("I see the XMR"). This is a **flag, not a money path**: it pays
  nothing. A false mark harms whoever set it. An order cannot be born after its own `readyBy`.
* `t1` - before it `claim` is allowed: before `readyBy` only with `ready`, from `readyBy` to `t1` even without it;
  from `t1` `claim` is forbidden, while `refund` is open to whoever presents the `locker`'s half. The claimer's
  `decline` is a third closing path: it returns the whole balance while no `ready` mark is set, and is still
  allowed after `t1` because it only accelerates the locker's own refund.

Birth requires `t1 > readyBy`, so the `claim` and `refund` windows do not overlap by a single second: the "who got
there first" race of the previous scheme (`t0`/`t1`) is gone.

Before `readyBy`, a `refund` is open **while no mark is set** (decision of 2026-09-30; there used to be a dead zone
here). After a mark, the claimer alone may take the ETH until `t1`; the depositor's refund returns at `t1`. This is
not an oversight but the price of the protection: the contract cannot see Monero, so the claim opens without the
mark after `readyBy`; otherwise the claimer could take the ETH without sending a single atom of XMR.

## Rescuing surplus: why only after closing and why always to the depositor

Money can end up on the escrow **beyond the usual paths**: a forced transfer bypassing `createOrderAndFund`
(another contract's `selfdestruct`), an accidental ETH transfer, a token transfer straight to the escrow address.
The contract has no `receive()`/`fallback()`, so a regular ETH transfer cannot be sent there - but
ways to bypass the usual path exist, and previously such money stayed on the contract "forever".

**The guard is the same in both rescue paths:** `if (!claimed && !refunded) revert NotClosed();`. While the
order is open, money is moved by exactly three paths - `claim`, `refund` and `decline`. `claim` and `refund`
publish a half; `decline` returns the whole balance without revealing one. What was deposited cannot be taken
outside them: otherwise the depositor would get the ETH back and still present their half for the XMR, while
`refund` also publishes the depositor's half - without that publication the Monero leg loses the guarantee that
the depositor will get their XMR. The test `testRescueRefusedWhileOrderIsOpen`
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

**Reentry needs no separate protection and has none.** The rescue functions do not change the order state at all and
the recipient is hard-wired. `claim`, `refund` and `decline` close the order before they pay, so a recipient that
calls back cannot be paid twice. `claim` makes several payments, and a contract that receives the first one can call
`rescueStrayEth()` while the rest is still in the escrow: that ETH would go to the `locker`, the next payment would
then lack it, and the WHOLE claim reverts, the rescue included. The order stays open and an ordinary claim still pays
in full. The contract has no `nonReentrant` modifier, and here it is not needed on the merits, rather than "not added
yet".

## Honest limitations - named by the code, not hidden

* **The contract cannot see Monero.** "The second side has locked XMR" is unverifiable for it; there is no oracle here
  and there will not be. The tie of the half to the address is confirmed by a DLEQ proof computed by the side
  that carries the risk, **before** acting; the contract is not an arbiter of the half's
  correctness but a machine of immutable rules.
* **`refund` requires the depositor's half.** "Anyone" means "anyone with the half": the watchtower does not have it
  and must not, so the watchtower can see the window open, but only the owner of the half can sign the refund.
* **A recipient that does not accept ETH halts settlement.** The transfer is a regular `call` with an
  `ok` check; there is no pull scheme. For a smart wallet the requirement "must be able to accept ETH"
  must be checked before creating the order. Covered by `testRefusingRecipientStopsClaim`.
* **The rescue functions are a last resort, not a working path.** While the order is open they do not help
  at all (by design), and `rescueStrayEth` with no surplus and `rescueToken` with no tokens refuse
  (`NothingToRescue`). If an order **never** closes, the surplus stays on the contract: an order can be closed
  only by `claim`/`refund`, and `refund` requires the depositor's half.
* **`termsHash` covers the depositor's view point** (`edViewPointLocker`): it is part of the formula, so a side that
  compares only `termsHash` sees a changed view point. The field still must be used when assembling the Monero
  address; the hash binds it, it does not interpret it.
* **The contract has bounds on the terms it can check:** `readyBy` must be in the future at birth, `t1 > readyBy`,
  the fee must equal `amount * feeBps / 10000`, the tip must fit the payout, and a commitment whose low 160 bits are
  zero is refused. Only the `v` 27/28 form of a signature is accepted, so one signed quote names one escrow. It still
  does not bound the amount itself or the length of the windows; the client holds those in its pre-sign guards.

**Creation and funding are one transaction.** There is no `fund()` any more: `createOrderAndFund` deploys the clone
and sends the exact required value in the same call. An order therefore cannot be funded twice, and a refund cannot
close an empty shell that a later deposit could re-open.

**Clone shape and salt namespace.** Every entry point checks the exact EIP-1167 proxy prefix and epilogue of the
877-byte clone code; a direct implementation call, a length-only lookalike or a non-canonical 877-byte
delegatecaller is refused. The guard proves the code shape, not where the clone came from: clients establish
authenticity against the real factory and deployment manifest. The factory stores salts per locker
(`escrowBySaltFor(locker, salt)`): another locker cannot consume or poison a salt. The legacy `escrowBySalt(salt)`
lookup remains for compatible readers and keeps reporting the first funded order, never zero after a second locker
uses the same salt; each locker's namespace names its own escrow. `xmrAmount` and `salt` are readable from the clone, and `xmrAmount` is part of `termsHash`; a zero `xmrAmount` is refused at birth.

## Tests

```bash
forge test                                                # the unit suite plus a short invariant campaign
forge test --match-path test/NinseiEscrow.t.sol           # the escrow's unit tests alone
node tools/check-fingerprint.mjs --teeth                  # the listed sources are the ones on disk
```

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


What is covered: the order conditions (a zero commitment, zero points including the view point,
`claimer == locker`, a zero amount, coinciding and swapped deadlines - all rejected), the exact deposit amount,
the ban on a second deposit, `markReady` only by the depositor and only in their own window, **`markReady` before the money is deposited**,
`claim` with the right/wrong half, `claim` without `ready` (refused one second before `readyBy`, paid **exactly at
`readyBy`**), the unmarked early `refund` closing **exactly at `readyBy`**, `claim` after `t1` and **exactly at `t1`**,
`refund` before `t1` (by nobody, including the depositor) and after `t1` (by anyone, but the money goes to the `locker`,
not the caller), **the claimer's `decline` (the whole balance, the fee included, back to the `locker`, no half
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

## The deployment order: what counts as success

0. **The factory and its vault are deployed together.** `Deploy.s.sol` deploys `NinseiEscrowFactory`; its constructor
   deploys the implementation and the one `NinseiFeeVault`, and the script returns `factory`, `cashier()` and the
   optional registry. There is no fee environment variable: the rate and recipient are signed into every quote.

   ```bash
   DEPLOY_REGISTRY=true forge script script/Deploy.s.sol \
     --rpc-url <rpc> --account <account> --sender <address> --broadcast
   ```

1. A release is deployed from a commit on `main` and recorded in `deployments/evm/<network>.json` (see below).
2. The manifest carries the tag, commit, compiler, factory, cashier, registry, implementation, implementation
   code hash, factory code hash and the factory block. `factory.cashier()` is read from the chain because the vault is
   created inside the factory's constructor.
3. A deployment is declared successful only after the address manifest is merged and the factory's `cashier()`,
   `implementation()` and `implementationCodeHash()` match the manifest. A client checks the same three values.

## Releasing: one script deploys, a PR records the addresses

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

The manifest carries the tag, commit, compiler, factory, cashier, registry, implementation, implementation code
hash, factory code hash, factory block and typed transaction references. It is the source of truth for the node and
the clients; addresses are not copied by hand.

## Release signing

Every pull request that adds or changes a manifest under `deployments/evm/` must include its detached OpenPGP
signature: `deployments/evm/<network>.json.asc`. CI verifies every changed manifest against
[`release-key.asc`](release-key.asc) and fails on a missing signature, a changed manifest byte, another key or
another subkey. The signature is made offline with the hardware token; the private key is never in this repository
or in CI.

The public key is the Ninsei Labs release key:

- primary key (certifies only): `4D24 EF9E 532B 003F A206  8AFC CE0C 637F E3AE F375`
- signing subkey: `1AF5 6ADE B1FE 01A3 772D  1ED3 E73A 48C7 5B9D 6AC4`

Check the key file directly with GnuPG:

    gpg --show-keys --with-subkey-fingerprints release-key.asc

After reviewing a manifest, sign its exact bytes with the signing subkey:

    gpg --import release-key.asc
    gpg --local-user 1AF56ADEB1FE01A3772D1ED3E73A48C75B9D6AC4! --detach-sign --armor \
      --output deployments/evm/arbitrum-sepolia.json.asc deployments/evm/arbitrum-sepolia.json

Verify it before opening the pull request:

    gpg --verify deployments/evm/arbitrum-sepolia.json.asc deployments/evm/arbitrum-sepolia.json

`gpg --verify` must report a good signature from the signing subkey. Any change to the manifest after signing
invalidates the signature; re-sign the exact file that is committed. A signature-only change is also verified
against the existing manifest. The existing Arbitrum Sepolia manifest predates this rule and stays unsigned until
its next change.

A key rotation replaces `release-key.asc`, the two fingerprints in `tools/check-manifest-signature.mjs` and this
section in one reviewed pull request. The key file and verifier paths are listed in `.github/CODEOWNERS`.

## What is next

Planned work is in this repository's issues. The addresses in force are in `deployments/evm/<network>.json`, those of
earlier releases in `deployments/archive`.

An adaptor signature in settlement is an OPTION without a decision or code: with it a garbage half could not settle at
all. Without it the protection rests on the checks each side makes before it signs or pays.
