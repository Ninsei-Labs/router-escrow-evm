# Recovery events, version 1

**The contract has five events.** `HalfRevealed(bytes32 half, bool byClaimer)`, `OrderTerms(...)`,
`Ready(address indexed by)`, `Declined(address indexed claimer)` and
`StrayRescued(address indexed token, address indexed to, uint256 amount)` - one event for both rescue paths:
`token == address(0)` means native ETH, otherwise it is a token address. From `HalfRevealed` both a claim and
a refund are visible (the `byClaimer` flag); `Declined` is the claimer's third closing path and reveals no half.
Creation with money gives `Ready(address(0))` - "Ready with zero" means "the money is deposited", not
"readiness". For an indexer this is a trap, and the state is read by a `status()` call anyway.

## Recovery event interface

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

This version describes the event interface independently of the quote format. Record incompatible changes in a new version.
