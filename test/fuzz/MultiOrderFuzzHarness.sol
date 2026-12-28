// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "../../OrderQuote.sol";
import {NinseiEscrow} from "../../NinseiEscrow.sol";
import {NinseiEscrowFactory} from "../../NinseiEscrowFactory.sol";
import {NinseiFeeVault} from "../../NinseiFeeVault.sol";
import {ReentrantFeeRecipient} from "../helpers/ReentrantFeeRecipient.sol";

interface IMultiFuzzVm {
    function deal(address who, uint256 amount) external;
    function warp(uint256 timestamp) external;
    function prank(address who) external;
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external returns (address);
}

contract MultiFuzzRegistry {
    mapping(address => address) private _providerOf;

    function setProviderOf(address key, address provider) external {
        _providerOf[key] = provider;
    }

    function providerOf(address key) external view returns (address) {
        return _providerOf[key];
    }
}

/// @dev A sell order's provider is the locker and must fund its own escrow. The quote key is delegated to this
/// contract through the registry, so no constructor-time impersonation is needed.
contract SellProvider {
    NinseiEscrowFactory private immutable factory;

    constructor(NinseiEscrowFactory factory_) {
        factory = factory_;
    }

    function create(OrderQuote.Quote calldata quote, bytes32 sigR, bytes32 sigS, uint8 sigV)
        external
        payable
        returns (NinseiEscrow)
    {
        return NinseiEscrow(payable(factory.createOrderAndFund{value: msg.value}(quote, sigR, sigS, sigV)));
    }

    receive() external payable {}
}

/// @title MultiOrderFuzzHarness - independent buy and sell orders under one factory and one cashier
/// @notice The single-order harness proves one deal's lifecycle. This one puts buy and sell orders in the same
///         factory and the same fee vault and asks the properties that only several orders can break:
///         one order's claim, refund or decline must not move another order's balance or status, the vault
///         must stay equal to the sum of its credits, and `termsHash`/`predict` must not change after birth.
contract MultiOrderFuzzHarness {
    IMultiFuzzVm private constant VM = IMultiFuzzVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant PROVIDER_KEY = 0xA11CE;
    uint256 private constant SELL_PROVIDER_KEY = 0xB0B;
    uint256 private constant SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    struct Order {
        OrderQuote.Quote quote;
        bytes32 sigR;
        bytes32 sigS;
        uint8 sigV;
        bytes32 commitLocker;
        NinseiEscrow escrow;
        address predicted;
        bytes32 termsHash;
        bool claimed;
    }

    address public provider;
    /// @dev The fee recipient of the first order. It re-enters `withdraw` from its payout, so the vault's
    /// properties are tested against a hostile recipient, not only against plain addresses.
    ReentrantFeeRecipient public reentrantRecipient;
    /// @dev Cleared the first time a timed action's outcome disagrees with its window, and never set again.
    bool public windowsExact = true;
    /// @dev Cleared if a sell claim does not pay the claimer `amount - fee`.
    bool public sellPayoutsExact = true;
    NinseiEscrowFactory public factory;
    NinseiFeeVault public vault;
    MultiFuzzRegistry public registry;
    SellProvider public sellProvider;
    address public sellQuoteKey;

    bytes32 public halfClaimer = keccak256("multi fuzz claimer half");
    bytes32 public halfLocker = keccak256("multi fuzz locker half");
    uint256 public readyBy;
    uint256 public t1;
    uint256 public setUpBalance;

    Order[] private orders;

    constructor() payable {
        VM.deal(address(this), 100 ether);
        provider = VM.addr(PROVIDER_KEY);
        // The provider funds the sell orders; the buy orders are funded by the harness.
        VM.deal(provider, 100 ether);
        registry = new MultiFuzzRegistry();
        registry.setProviderOf(provider, provider);
        factory = new NinseiEscrowFactory();
        vault = NinseiFeeVault(factory.cashier());
        sellProvider = new SellProvider(factory);
        sellQuoteKey = VM.addr(SELL_PROVIDER_KEY);
        registry.setProviderOf(sellQuoteKey, address(sellProvider));
        VM.deal(address(sellProvider), 100 ether);
        readyBy = block.timestamp + 1 days;
        t1 = block.timestamp + 2 days;

        reentrantRecipient = new ReentrantFeeRecipient(vault);
        _makeOrder(1 ether, 100, address(reentrantRecipient), 1, false);
        _makeOrder(2 ether, 50, address(0xFEE2), 2, false);
        _makeOrder(0.5 ether, 200, address(0xFEE3), 3, false);
        // SELL ORDERS: the provider is the locker and this harness is the claimer, so the fee is deducted from
        // the payout rather than added to the deposit.
        _makeOrder(0.4 ether, 100, address(0xFEE4), 4, true);
        _makeOrder(0.75 ether, 200, address(0xFEE5), 5, true);
        setUpBalance = _totalBalance();
    }

    function _totalBalance() private view returns (uint256 total) {
        total = address(this).balance + provider.balance + address(sellProvider).balance;
        for (uint256 i = 0; i < orders.length; i++) {
            total += address(orders[i].escrow).balance;
            total += orders[i].quote.feeRecipient.balance;
            total += vault.balanceOf(orders[i].quote.feeRecipient);
        }
    }

    function _makeOrder(uint256 amount, uint256 feeBps, address feeRecipient, uint256 nonce, bool sell) private {
        Order storage o = orders.push();
        o.quote = _quote(amount, feeBps, feeRecipient, nonce, sell);
        (o.sigV, o.sigR, o.sigS) = VM.sign(
            sell ? SELL_PROVIDER_KEY : PROVIDER_KEY, OrderQuote.digest(o.quote, address(factory), block.chainid)
        );
        o.commitLocker = _commit(halfLocker);
        o.predicted = factory.predict(o.quote, o.sigR, o.sigS, o.sigV);
        if (sell) {
            o.escrow = sellProvider.create{value: amount}(o.quote, o.sigR, o.sigS, o.sigV);
        } else {
            o.escrow = NinseiEscrow(
                payable(factory.createOrderAndFund{value: amount + o.quote.fee}(o.quote, o.sigR, o.sigS, o.sigV))
            );
        }
        o.termsHash = o.escrow.termsHash();
    }

    function _quote(uint256 amount, uint256 feeBps, address feeRecipient, uint256 nonce, bool sell)
        private
        view
        returns (OrderQuote.Quote memory)
    {
        return OrderQuote.Quote({
            provider: sell ? address(sellProvider) : provider,
            quoteKey: sell ? sellQuoteKey : provider,
            registry: address(registry),
            cashier: address(vault),
            locker: sell ? address(sellProvider) : address(this),
            claimer: sell ? address(this) : provider,
            amount: amount,
            readyBy: uint64(readyBy),
            t1: uint64(t1),
            salt: keccak256(abi.encode("multi fuzz order", nonce)),
            commitHalfClaimer: _commit(halfClaimer),
            edPointClaimer: bytes32(uint256(1)),
            chainId: block.chainid,
            feeBps: feeBps,
            fee: (amount * feeBps) / 10_000,
            feeRecipient: feeRecipient,
            validUntil: uint64(block.timestamp + 365 days),
            nonce: nonce,
            xmrAmount: 1e12,
            claimTip: 0.001 ether,
            commitHalfLocker: _commit(halfLocker),
            edPointLocker: _point(nonce),
            edViewPointLocker: _view(nonce)
        });
    }

    function _point(uint256 nonce) private pure returns (bytes32) {
        return bytes32(uint256(10 + nonce));
    }

    function _view(uint256 nonce) private pure returns (bytes32) {
        return bytes32(uint256(20 + nonce));
    }

    function _commit(bytes32 half) private pure returns (bytes32) {
        address pointAddress = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return bytes32(uint256(uint160(pointAddress)));
    }

    function count() external view returns (uint256) {
        return orders.length;
    }

    function escrowAt(uint256 i) public view returns (NinseiEscrow) {
        require(i < orders.length, "order index");
        return orders[i].escrow;
    }

    receive() external payable {
        for (uint256 i = 0; i < orders.length; i++) {
            if (msg.sender == address(orders[i].escrow)) return;
        }
        revert("only an escrow");
    }

    // ACTIONS: EACH ONE NAMES THE ORDER IT TOUCHES.

    /// @dev THE FUZZER CHOOSES THE TIME: -2 to +2 seconds around `readyBy` and around `t1`, inside the early window,
    /// or a day after `t1`. Boundary bugs live in those seconds, and nobody has to name them.
    function _warp(uint8 time) private {
        uint256 slot = uint256(time) % 12;
        if (slot < 5) VM.warp(readyBy - 2 + slot);
        else if (slot < 10) VM.warp(t1 - 7 + slot);
        else if (slot == 10) VM.warp(readyBy - 12 hours);
        else VM.warp(t1 + 1 days);
    }

    function _open(uint256 i) private view returns (bool) {
        return !orders[i].escrow.claimed() && !orders[i].escrow.refunded();
    }

    /// @dev Record whether a timed action succeeded exactly when its window says it must. Every party here accepts
    /// ETH and every half is right, so the window and the order's state are the only reasons left to refuse.
    function _expect(bool expected, bool succeeded) private {
        if (expected != succeeded) windowsExact = false;
    }

    function markReadyAction(uint256 i, uint8 time) external {
        i = i % orders.length;
        _warp(time);
        bool expected = _open(i) && !orders[i].escrow.ready() && block.timestamp < readyBy;
        bool succeeded;
        VM.prank(orders[i].quote.locker);
        try orders[i].escrow.markReady() {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    function claimAction(uint256 i, uint8 time) external {
        _claim(i % orders.length, time);
    }

    /// @dev A direct sell claim makes the payout property reachable even when the fuzzer never selects the sell
    /// order, and gives the mutation run a deterministic call site. The index comes from the live order count
    /// instead of a literal: the optimizer folds a constant call away and leaves the line out of the source map,
    /// so the coverage check sees no executed line even when this action ran.
    function claimFirstSellAction(uint8 time) external {
        _claim(orders.length - 2, time);
    }

    function _claim(uint256 i, uint8 time) private {
        _warp(time);
        bool expected = _open(i) && (orders[i].escrow.ready() || block.timestamp >= readyBy) && block.timestamp < t1;
        bool succeeded;
        // A sell pays this harness directly because the harness is its claimer. Measure that transfer: the
        // buy orders pay the provider and the harness receives only the tip, so they are not comparable here.
        uint256 beforeBalance = address(this).balance;
        try orders[i].escrow.claim(halfClaimer) {
            succeeded = true;
            if (orders[i].quote.claimer != orders[i].quote.provider) {
                uint256 paid = address(this).balance - beforeBalance;
                if (paid != orders[i].quote.amount - orders[i].quote.fee) sellPayoutsExact = false;
            }
        } catch {}
        _expect(expected, succeeded);
        if (orders[i].escrow.claimed()) orders[i].claimed = true;
    }

    function refundAction(uint256 i, uint8 time) external {
        i = i % orders.length;
        _warp(time);
        bool expected = _open(i) && (block.timestamp >= t1 || (!orders[i].escrow.ready() && block.timestamp < readyBy));
        bool succeeded;
        try orders[i].escrow.refund(halfLocker) {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    function declineAction(uint256 i, uint8 time) external {
        i = i % orders.length;
        _warp(time);
        bool expected = _open(i) && !orders[i].escrow.ready();
        bool succeeded;
        VM.prank(orders[i].quote.claimer);
        try orders[i].escrow.decline() {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    /// @dev The recipient withdraws its own credit; the re-entrant one calls `withdraw` itself and re-enters it.
    function withdrawAction(uint256 i) external {
        i = i % orders.length;
        address recipient = orders[i].quote.feeRecipient;
        if (recipient == address(reentrantRecipient)) {
            try reentrantRecipient.pull() {} catch {}
        } else {
            VM.prank(recipient);
            try vault.withdraw() {} catch {}
        }
    }

    // PROPERTIES

    /// @notice Every mark, claim, refund and decline succeeded exactly when the order's state and the clock allowed it.
    function property_windows_are_exact() public view returns (bool) {
        return windowsExact;
    }

    function property_outcomes_are_exclusive() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            (,, bool refunded,) = orders[i].escrow.status();
            if (orders[i].escrow.claimed() && refunded) return false;
        }
        return true;
    }

    function property_closed_order_is_empty() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            (,, bool refunded, uint256 balance) = orders[i].escrow.status();
            if ((orders[i].escrow.claimed() || refunded) && balance != 0) return false;
        }
        return true;
    }

    function property_open_order_holds_its_deposit() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            (bool funded, bool isClaimed, bool isRefunded, uint256 balance) = orders[i].escrow.status();
            uint256 deposit = orders[i].quote.claimer == orders[i].quote.provider
                ? orders[i].quote.amount + orders[i].quote.fee
                : orders[i].quote.amount;
            if (funded && !isClaimed && !isRefunded && balance != deposit) return false;
        }
        return true;
    }

    /// @notice A sell pays its claimer exactly `amount - fee`; the fee is never left in the payout.
    function property_sell_payout_is_net() public view returns (bool) {
        return sellPayoutsExact;
    }

    /// @notice No ETH is created or destroyed across the buy and sell orders.
    function property_eth_is_conserved() public view returns (bool) {
        return _totalBalance() == setUpBalance;
    }

    function property_terms_hash_never_moves() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            if (orders[i].escrow.termsHash() != orders[i].termsHash) return false;
        }
        return true;
    }

    function property_predict_matches_birth() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            Order storage o = orders[i];
            if (factory.predict(o.quote, o.sigR, o.sigS, o.sigV) != address(o.escrow)) {
                return false;
            }
        }
        return true;
    }

    function property_vault_is_solvent() public view returns (bool) {
        uint256 sum = 0;
        for (uint256 i = 0; i < orders.length; i++) {
            sum += vault.balanceOf(orders[i].quote.feeRecipient);
        }
        // Permissionless deposits and forced ETH can raise the vault balance above the credits; solvency is a
        // lower bound, not equality.
        return address(vault).balance >= sum;
    }

    function property_credit_is_per_claimed_order() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            address recipient = orders[i].quote.feeRecipient;
            uint256 expected = 0;
            for (uint256 j = 0; j < orders.length; j++) {
                if (orders[j].claimed && orders[j].quote.feeRecipient == recipient) expected += orders[j].quote.fee;
            }
            // What the recipient really holds: its remaining credit plus the ETH it received. A recipient that
            // re-enters `withdraw` and takes another's fee shows up here, not only in the vault's solvency.
            if (vault.balanceOf(recipient) + recipient.balance != expected) return false;
        }
        return true;
    }

    function property_orders_are_distinct() public view returns (bool) {
        for (uint256 i = 0; i < orders.length; i++) {
            for (uint256 j = i + 1; j < orders.length; j++) {
                if (address(orders[i].escrow) == address(orders[j].escrow)) return false;
            }
        }
        return true;
    }

    // Echidna reads the `echidna_` prefix; Medusa reads `property_`. They are aliases of one body.
    function echidna_windows_are_exact() external view returns (bool) {
        return property_windows_are_exact();
    }

    function echidna_outcomes_are_exclusive() external view returns (bool) {
        return property_outcomes_are_exclusive();
    }

    function echidna_closed_order_is_empty() external view returns (bool) {
        return property_closed_order_is_empty();
    }

    function echidna_open_order_holds_its_deposit() external view returns (bool) {
        return property_open_order_holds_its_deposit();
    }

    function echidna_sell_payout_is_net() external view returns (bool) {
        return property_sell_payout_is_net();
    }

    function echidna_eth_is_conserved() external view returns (bool) {
        return property_eth_is_conserved();
    }

    function echidna_terms_hash_never_moves() external view returns (bool) {
        return property_terms_hash_never_moves();
    }

    function echidna_predict_matches_birth() external view returns (bool) {
        return property_predict_matches_birth();
    }

    function echidna_vault_is_solvent() external view returns (bool) {
        return property_vault_is_solvent();
    }

    function echidna_credit_is_per_claimed_order() external view returns (bool) {
        return property_credit_is_per_claimed_order();
    }

    function echidna_orders_are_distinct() external view returns (bool) {
        return property_orders_are_distinct();
    }
}
