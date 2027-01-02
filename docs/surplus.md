# Stray ETH and tokens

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
checks that rescue fails while the order is open and `ready` is set. A claim pays the [agreed payout](fees.md)
after the applicable deductions. Surplus ETH stays on the closed escrow until rescued for the locker.
A refund or decline returns the whole balance, including any surplus, to the locker.

**The caller does not choose the recipient.** In both functions the recipient is hard-wired - `locker`, the one who deposited
ETH. Neither has a destination-address parameter, so the caller cannot redirect someone else's money.
Anyone may call (like `refund`) - for the same reason: otherwise the one who is owed could be
frozen simply by not calling the function.

**The customer's policy: both ETH and tokens go to the DEPOSITOR.** After `claim` the ETH has already gone to the claimer,
so whatever accidentally ended up here goes to the `locker`; after `refund` or `decline` - all the more so. For tokens this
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
