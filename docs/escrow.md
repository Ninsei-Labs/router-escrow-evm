# Order terms and settlement

## Contract files

A Foundry project with no dependencies: no `forge-std`, no
submodule, no `lib/` - the tests declare the cheat codes they need themselves (see `test/NinseiEscrow.t.sol`).

```
NinseiEscrow.sol          one contract = one order: markReady(), claim(bytes32) | refund(bytes32) | decline(),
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
| `claim(halfClaimer)` | anyone, with the claimer's half | before `t1`; before `readyBy` only with `ready` | the `claimer` receives the payout in full when they call. Otherwise the sender takes the signed `claimTip` (bounded by the payout itself) from it; `fee` is credited to the cashier, and the half is published (`HalfRevealed`) |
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

See [recovery events](recovery-events-v1.md) for the signatures and indexed fields.

## What is not here - and that is the point

Orders use fixed EIP-1167 proxy clones. No owner, no admin functions, no upgrade, no oracle, no pause,
no way to take the money "by decision". The fee EXISTS, but it is not a function or a setting: its rate, value and recipient are signed
order conditions, carried in the quote and checked at creation (see [deposits, fees and claim tips](fees.md)). The two rescue functions (`rescueStrayEth`, `rescueToken`) are **not an
exception to that rule**: they pay to exactly one address fixed when the order is created
(`locker`), only after the order is closed, and only what ended up on the contract **besides** the usual
paths. Neither of them can be aimed at a foreign address or at an open order - that is pinned
by the [contract tests](contract-tests.md). See [stray ETH and tokens](surplus.md) for both rescue paths.

Only **native ETH** in settlement, no ERC-20: a token issuer can freeze the contract or the recipient's
address after the half is revealed, while fee-on-transfer/rebasing tokens break exact amount accounting - and
an inaccuracy after the half is revealed is irreversible. A token is exchanged for ETH **before** the escrow (in the same
transaction). Tokens that accidentally end up on the escrow are **not accounted for** by the contract and it never moves
them itself: they can only be returned to the depositor with `rescueToken` after closing.

## There are two deadlines, and the windows do not overlap

* `readyBy` - before it the `locker` marks `ready` ("I see the XMR"). This is a **flag, not a money path**: it pays
  nothing. A false mark harms whoever set it. An order cannot be born at or after its own `readyBy`.
* `t1` - before it `claim` is allowed: before `readyBy` only with `ready`, from `readyBy` to `t1` even without it;
  from `t1` `claim` is forbidden, while `refund` is open to whoever presents the `locker`'s half. The claimer's
  `decline` is a third closing path: it returns the whole balance while no `ready` mark is set, and is still
  allowed after `t1` because it only accelerates the locker's own refund.

Birth requires `t1 > readyBy`, so the `claim` and `refund` windows do not overlap by a single second: the "who got
there first" race of the previous scheme (`t0`/`t1`) is gone.

Before `readyBy`, a `refund` is open **while no mark is set** (decision of 2026-09-30; there used to be a dead zone
here). After a mark, anyone with the claimer's half may submit the claim until `t1`. The depositor's refund returns at
`t1`. The contract cannot see Monero. At `readyBy` a claim opens even without the mark, so without the early
refund the claimer could take the ETH without sending a single atom of XMR.

## Honest limitations - named by the code, not hidden

* **The contract cannot see Monero.** "The second side has locked XMR" is unverifiable for it; there is no oracle here
  and there will not be. The tie of the half to the address is confirmed by a DLEQ proof computed by the side
  that carries the risk, **before** acting; the contract is not an arbiter of the half's
  correctness but a machine of immutable rules.
* **`refund` requires the depositor's half.** "Anyone" means "anyone with the half": the watchtower does not have it
  and must not, so the watchtower can see the window open, but submitting the refund requires the half.
* **A recipient that does not accept ETH halts settlement.** The transfer is a regular `call` with an
  `ok` check; there is no pull scheme. For a smart wallet the requirement "must be able to accept ETH"
  must be checked before creating the order. Covered by `testRefusingRecipientStopsClaim`.
* **The rescue functions are a last resort, not a working path.** While the order is open they do not help
  at all (by design), and `rescueStrayEth` with no surplus and `rescueToken` with no tokens refuse
  (`NothingToRescue`). If an order **never** closes, the surplus stays on the contract: an order can be closed
  only by `claim`, `refund` or `decline`, and `refund` requires the depositor's half.
* **`termsHash` covers the depositor's view point** (`edViewPointLocker`): it is part of the formula, so a side that
  compares only `termsHash` sees a changed view point. The field still must be used when assembling the Monero
  address; the hash binds it, it does not interpret it.
* **The contract has bounds on the terms it can check:** `readyBy` must be in the future at birth, `t1 > readyBy`,
  the fee must equal `amount * feeBps / 10000`, the tip must fit the payout, and a commitment whose low 160 bits are
  zero is refused. Only the `v` 27/28 form of a signature is accepted, so one signed quote names one escrow. It still
  does not bound the amount itself or the length of the windows; the client holds those in its pre-sign guards.

## Creation and funding

**Creation and funding are one transaction.** There is no `fund()` any more: `createOrderAndFund` deploys the clone
and sends the exact required value in the same call. An order therefore cannot be funded twice, and a refund cannot
close an empty shell that a later deposit could re-open.

## Clone shape and salt namespace

Every entry point checks the exact EIP-1167 proxy prefix and epilogue of the 877-byte clone code; a direct implementation call, a length-only lookalike or a non-canonical 877-byte
delegatecaller is refused. The guard proves the code shape, not where the clone came from: clients establish
authenticity against the real factory and [deployment manifest](manifests.md). The factory stores salts per locker
(`escrowBySaltFor(locker, salt)`): another locker cannot consume or poison a salt. The legacy `escrowBySalt(salt)`
lookup remains for compatible readers and keeps reporting the first funded order, never zero after a second locker
uses the same salt; each locker's namespace names its own escrow. `xmrAmount` and `salt` are readable from the clone, and `xmrAmount` is part of `termsHash`; a zero `xmrAmount` is refused at birth.

See also [open settlement questions](design.md) and [contract release checks](releases.md).
