<p align="center">
  <img src="docs/img/banner.png" width="100%" alt="Ninsei Contracts, source code of the smart contracts for Ninsei swaps">
</p>

<h1 align="center">Ninsei Contracts</h1>

<p align="center">
  Solidity source code of the smart contracts that hold the ETH during a Ninsei swap.<br>
  They have no owner or administrator.
</p>

<p align="center">
  <a href="https://github.com/Ninsei-Labs/router-escrow-evm/actions/workflows/ci.yml?query=branch%3Amain"><img src="https://img.shields.io/github/actions/workflow/status/Ninsei-Labs/router-escrow-evm/ci.yml?branch=main&amp;style=flat-square&amp;label=CI&amp;labelColor=2b2740&amp;logo=githubactions&amp;logoColor=white" alt="CI on main"></a>
  <a href="#licence"><img src="docs/img/badges/licence.svg" alt="MIT licence"></a>
  <a href="https://x.com/ninsei_finance"><img src="docs/img/badges/x.svg" alt="Follow Ninsei on X"></a>
</p>

> [!WARNING]
> **Test network only**<br>
> The contracts are deployed on Arbitrum Sepolia, chain ID 421614. Never send them real ETH.

## What is here

| Contract | What it does |
| --- | --- |
| [NinseiEscrow](NinseiEscrow.sol) | Holds the ETH of one swap until it is claimed or returned |
| [NinseiEscrowFactory](NinseiEscrowFactory.sol) | Creates an escrow for each swap when the ETH is locked |
| [NinseiMakerRegistry](NinseiMakerRegistry.sol) | Lists the makers and the keys that sign their quotes |
| [NinseiFeeVault](NinseiFeeVault.sol) | Collects the fees, which only their recipient can withdraw |

The [Ninsei whitepaper](https://ninsei.finance/whitepaper) explains how a whole swap works and what each side has to trust.

## Deployed contracts

On Arbitrum Sepolia:

| Contract | Address |
| --- | --- |
| NinseiEscrowFactory | [`0x30D91b6121faAF335b502350AddA94675Cf3a778`](https://sepolia.arbiscan.io/address/0x30D91b6121faAF335b502350AddA94675Cf3a778) |
| NinseiEscrow | [`0x2a03696cc00B812cfFA4E43F9C1fe0ad0027ce8E`](https://sepolia.arbiscan.io/address/0x2a03696cc00B812cfFA4E43F9C1fe0ad0027ce8E) |
| NinseiMakerRegistry | [`0x92191Dc3517E15DB6468628b1a493576728A9798`](https://sepolia.arbiscan.io/address/0x92191Dc3517E15DB6468628b1a493576728A9798) |
| NinseiFeeVault | [`0x44f676ac93ACE3Ef2b786c6B2Ec133e0FafBa5Eb`](https://sepolia.arbiscan.io/address/0x44f676ac93ACE3Ef2b786c6B2Ec133e0FafBa5Eb) |

The source code of all four is [verified on Sourcify](https://repo.sourcify.dev/421614/0x30D91b6121faAF335b502350AddA94675Cf3a778). `NinseiEscrow` is the template: the factory makes a copy of it for every swap. The full record is in [the deployment file](deployments/evm/arbitrum-sepolia.json).

## One order, two deadlines

The **locker** deposits ETH. The **claimer** can collect it. If you buy XMR, you are the locker. If you sell XMR, you are the claimer.

Only the locker can fund the order. The [factory](NinseiEscrowFactory.sol) creates the escrow in that same transaction. The [order terms](OrderQuote.sol) set [two deadlines](docs/escrow.md#there-are-two-deadlines-and-the-windows-do-not-overlap), both measured against the block timestamp.

<p align="center">
  <img src="docs/img/order.svg" width="536" alt="Before readyBy an unmarked order allows a refund and a marked order allows a claim. From readyBy until t1 either allows a claim. From t1 either allows a refund. The claimer may also decline any open, unmarked order.">
</p>

- **Before `readyBy`**, a refund is possible until the locker calls `markReady` to confirm the XMR payment. Only the locker can set this mark. It opens claims immediately and closes early refunds.
- **At `readyBy`**, early refunds end and claims open even without the mark. The [escrow](NinseiEscrow.sol) cannot check Monero itself.
- **At `t1`**, claims close and refunds open for every order still in escrow. Nothing moves automatically.

## Who can move the ETH

A claim or refund reveals one half of the shared Monero spend key. Anyone with the correct half can submit the call. The order fixes the payout and refund addresses.

- **`claim`** requires the claimer’s half. The claimer keeps the full payout if they submit the claim. Any other sender receives the agreed tip from that payout.
- **`refund`** requires the locker’s half. The entire balance returns to the locker.
- **`decline`** is available only to the claimer while the order is open and unmarked, even after `t1`. It returns the entire balance to the locker without revealing either half.

If a recipient rejects the ETH transfer, the call reverts and the order stays open. After the order closes, anyone can return [stray ETH or tokens](docs/surplus.md) to the locker. No caller can redirect them.

## Fees

When you buy XMR, you deposit the ETH amount plus the fee. When you sell XMR, the maker deposits the ETH amount and the fee comes out of your payout.

The order fixes the [fee recipient and the rate](docs/fees.md), capped at 2%. The escrow credits the [fee vault](NinseiFeeVault.sol) only on a successful claim. Only the recipient can withdraw that credit.

## Build and test

Run these commands from the repository root with Foundry. The [build settings](foundry.toml) pin Solidity 0.8.39. No external Solidity libraries are required.

```bash
forge build
forge test
```

The [escrow tests](test/NinseiEscrow.t.sol) check both sides of each deadline. The [maker registry tests](test/NinseiMakerRegistry.t.sol) cover registration, delegation and revocation.

## Licence

[MIT](LICENSE)
