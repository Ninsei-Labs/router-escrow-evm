# Deposits, fees and claim tips

## The fee: immutable, but a fee

Since 2026-09-27 the escrow withholds the NinseiSwap fee. The shape was chosen so that **atomicity does not suffer
and a failed deal incurs no escrow fee**. The `locker` funds the deposit in both directions.
On a buy that is the user (deposit `amount + fee`, payout `amount`). On a sell it is the provider
(deposit `amount`, payout `amount - fee`). The `claim()` call credits `fee` to the fee recipient in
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
Creation and funding happen in one transaction. A later successful claim pays out the ETH and credits the fee
in the same transaction.

Why the recipient comes from the SIGNED QUOTE: neither the factory nor the escrow holds a fee setting, so there is
nothing to administer and no owner who could change it. Whoever creates the order cannot alter the fee or its
recipient: the escrow recovers the maker's signature over the whole quote at birth, and another rate, value or
recipient is another quote that the maker did not sign. The contract does not judge WHO the recipient is: the SDK
compares it with the recipient the relay publishes before the client funds the order.

**The fee is part of the conditions digest** (`termsHash`): both sides sign the same value, so it cannot be slipped in
after signing. `fee` and `feeRecipient` are also readable from the chain together with the rest of the order.

**The claim tip is a gas gift, not a second fee.** The signed `claimTip` follows the claim gas price, not the sale
size: the contract accepts any tip that fits in the payout (`amount` on a buy, `amount - fee` on a sell), without a
share cap. A claimer who submits the claim keeps the whole payout. Any other caller receives the tip from it.
The SDK caps it at twice its estimate of the claim gas. A dead fee recipient (the escrow itself, the
cashier or the factory) is refused at birth, and `NinseiFeeVault.withdrawTo(to)` lets a credited recipient that
cannot receive ETH at its own address name a payable destination. The vault itself cannot be a recipient; forced
ETH stays in the vault and is not part of any recipient's credit.

**`rescueStrayEth()` does not touch the fee.** The fee is credited in `claim()`; after a claim, refund or decline the
escrow's ordinary balance is zero. This [rescue function](surplus.md) returns any balance that arrived separately to the `locker`,
without splitting it and without subtracting a fee. The rule "rescue functions pay only the `locker` and only
after closing" is unchanged.
