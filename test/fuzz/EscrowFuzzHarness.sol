// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "../../OrderQuote.sol";
import {NinseiEscrow} from "../../NinseiEscrow.sol";
import {NinseiEscrowFactory} from "../../NinseiEscrowFactory.sol";
import {NinseiFeeVault} from "../../NinseiFeeVault.sol";

/// @dev The cheatcode surface shared by Foundry, Echidna and Medusa. All three expose the same address.
interface IFuzzVm {
    function deal(address who, uint256 amount) external;
    function warp(uint256 timestamp) external;
    function prank(address who) external;
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external returns (address);
    function etch(address who, bytes calldata code) external;
}

/// @dev The registry stand-in: the escrow only asks whose key this is.
contract FuzzRegistry {
    mapping(address => address) private _providerOf;

    function setProviderOf(address key, address provider) external {
        _providerOf[key] = provider;
    }

    function providerOf(address key) external view returns (address) {
        return _providerOf[key];
    }
}

/// @dev The smallest ERC-20 surface `rescueToken` uses: `balanceOf` and `transfer`.
contract FuzzToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev The same surface, but its transfer always reports failure. `rescueToken` must refuse it and keep the
/// token in the escrow rather than pretend the rescue worked.
contract FuzzBadToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

/// @title EscrowFuzzHarness - the state machine the deep fuzzers drive
///
/// WHAT IT IS. One funded BUY order, owned by this contract as the locker, with the provider as the claimer.
/// The harness exposes the real public entry points (`markReady`, `claim`, `refund`, `decline`, `rescueStrayEth`,
/// `rescueToken`, `withdraw` and a second `initialize`) and the fuzzers call them in any order. Every call goes
/// to the real factory, the real clone and the real cashier: no mock of the money path.
///
/// WHY A BUY. The provider must sign the quote, and the locker must be `msg.sender` of `createOrderAndFund`.
/// In a buy those are different parties: the provider signs (its key is fixed here) and this harness funds the
/// order (it is the caller). A sell would require the signer to be the funding caller, which a fuzz contract
/// cannot be without the signer's key.
///
/// The halves are fixed and their commitments are computed the same way the escrow checks them: the address
/// of `half.G` through the ecrecover trick. The quote signature is covered only by `badSignatureAction`, which
/// proves the wrong-key refusal; the successful signature path has its own vectors in the unit tests.
contract EscrowFuzzHarness {
    IFuzzVm private constant VM = IFuzzVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant PROVIDER_KEY = 0xA11CE;
    uint256 private constant SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    address private constant FEE_RECIPIENT = address(0xFEE);
    address private constant STRANGER = address(0x5EE);

    address public provider;
    NinseiEscrowFactory public factory;
    NinseiFeeVault public vault;
    FuzzToken public strayToken;
    FuzzBadToken public badToken;
    FuzzRegistry public registry;
    NinseiEscrow public escrow;

    OrderQuote.Quote public orderQuote;
    bytes32 public quoteSigR;
    bytes32 public quoteSigS;
    uint8 public quoteSigV;
    /// @dev Cleared the first time a timed action's outcome disagrees with its window, and never set again: a later
    /// action moves the clock, so the property must keep what an earlier call saw.
    bool public windowsExact = true;
    /// @dev Set if a claim with a wrong half closes an open order.
    bool public badHalfClosed = false;
    bool public rejectRefund;
    bool public badTermsRan;
    bool public badTermsExpected;
    bool public badSignatureRan;
    bool public badSignatureExpected;
    bool public saltReuseRan;
    bool public saltReuseExpected;
    bool public directInitializeRan;
    bool public directInitializeExpected;
    bool public reinitializeRan;
    bool public reinitializeExpected;
    bool public declined;
    uint256 public injectedEth;

    bytes32 public halfClaimer = keccak256("nin sei fuzz claimer half");
    bytes32 public halfLocker = keccak256("nin sei fuzz locker half");

    uint256 public amount = 1 ether;
    uint256 public feeBps = 100;
    uint256 public fee = 0.01 ether;
    uint256 public claimTip = 0.001 ether;
    uint256 public deposit;
    uint256 public setUpBalance;

    uint64 public readyBy;
    uint64 public t1;

    constructor() payable {
        VM.deal(address(this), 100 ether);
        provider = VM.addr(PROVIDER_KEY);
        registry = new FuzzRegistry();
        registry.setProviderOf(provider, provider);
        factory = new NinseiEscrowFactory();
        vault = NinseiFeeVault(factory.cashier());
        strayToken = new FuzzToken();
        badToken = new FuzzBadToken();

        readyBy = uint64(block.timestamp + 1 days);
        t1 = uint64(block.timestamp + 2 days);
        deposit = amount + fee;

        OrderQuote.Quote memory quote = OrderQuote.Quote({
            provider: provider,
            quoteKey: provider,
            registry: address(registry),
            cashier: address(vault),
            locker: address(this),
            claimer: provider,
            amount: amount,
            readyBy: readyBy,
            t1: t1,
            salt: keccak256("nin sei fuzz order"),
            commitHalfClaimer: _commit(halfClaimer),
            edPointClaimer: bytes32(uint256(1)),
            chainId: block.chainid,
            feeBps: feeBps,
            fee: fee,
            feeRecipient: FEE_RECIPIENT,
            validUntil: uint64(block.timestamp + 365 days),
            nonce: 1,
            xmrAmount: 1e12,
            claimTip: claimTip,
            commitHalfLocker: _commit(halfLocker),
            edPointLocker: bytes32(uint256(2)),
            edViewPointLocker: bytes32(uint256(3))
        });

        (uint8 v, bytes32 r, bytes32 s) =
            VM.sign(PROVIDER_KEY, OrderQuote.digest(quote, address(factory), block.chainid));
        orderQuote = quote;
        quoteSigR = r;
        quoteSigS = s;
        quoteSigV = v;
        escrow = NinseiEscrow(payable(factory.createOrderAndFund{value: deposit}(quote, r, s, v)));
        // The harness must be able to receive the refund, exactly as a user's wallet would.
        setUpBalance = address(this).balance + deposit;
    }

    /// @dev Only the escrow may send ETH here. The fuzzer would otherwise treat a bare transfer as an action
    /// and change the balance the conservation property measures.
    receive() external payable {
        require(msg.sender == address(escrow) && !rejectRefund, "only the escrow");
    }

    /// @dev The same check the escrow runs: the address of `half.G`, without curve arithmetic.
    function _commit(bytes32 half) private pure returns (bytes32) {
        address pointAddress = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return bytes32(uint256(uint160(pointAddress)));
    }

    /// @dev The same runtime shape the factory deploys: the 45-byte proxy followed by the ABI-encoded conditions.
    /// Used only to create a clone with deliberately bad terms for the `BadTerms` branch.
    function _cloneRuntime(OrderQuote.Quote memory quote, bytes32 sigR, bytes32 sigS, uint8 sigV)
        private
        view
        returns (bytes memory)
    {
        bytes memory proxy = abi.encodePacked(
            hex"363d3d373d3d3d363d73", factory.implementation(), hex"5af43d82803e903d91602b57fd5bf3"
        );
        return abi.encodePacked(proxy, abi.encode(quote, sigR, sigS, sigV));
    }

    /// @dev THE FUZZER CHOOSES THE TIME: -2 to +2 seconds around `readyBy` and around `t1`, inside the early window,
    /// or a day after `t1`. Boundary bugs live in those seconds, and nobody has to name them.
    function _warp(uint8 time) private {
        uint256 slot = uint256(time) % 12;
        if (slot < 5) VM.warp(uint256(readyBy) - 2 + slot);
        else if (slot < 10) VM.warp(uint256(t1) - 7 + slot);
        else if (slot == 10) VM.warp(uint256(readyBy) - 12 hours);
        else VM.warp(uint256(t1) + 1 days);
    }

    function _open() private view returns (bool) {
        return !escrow.claimed() && !escrow.refunded();
    }

    /// @dev Record whether a timed action succeeded exactly when its window says it must. Every party here accepts
    /// ETH and every half is right, so the window and the order's state are the only reasons left to refuse.
    function _expect(bool expected, bool succeeded) private {
        if (expected != succeeded) windowsExact = false;
    }

    /// @dev The locker (this harness) marks the order ready: once, on an open order, only before `readyBy`.
    function markReadyAction(uint8 time) external {
        _warp(time);
        bool expected = _open() && !escrow.ready() && block.timestamp < readyBy;
        bool succeeded;
        try escrow.markReady() {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    /// @dev Anyone can send the claim: the harness is not the claimer, so the tip goes to it. The claim is open before
    /// `t1`, and before `readyBy` only with the mark.
    function claimAction(uint8 time) external {
        _warp(time);
        bool expected = _open() && (escrow.ready() || block.timestamp >= readyBy) && block.timestamp < t1;
        bool succeeded;
        try escrow.claim(halfClaimer) {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    /// @dev A wrong half must never close an order, even when the claim window is open.
    function claimBadHalfAction(uint8 time) external {
        bool wasOpen = _open();
        _warp(time);
        try escrow.claim(bytes32(uint256(0xBAD))) {} catch {}
        if (wasOpen && !_open()) badHalfClosed = true;
    }

    /// @dev The locker's half returns the whole balance before `readyBy` while there is no mark, or from `t1`.
    function refundAction(uint8 time) external {
        _warp(time);
        bool expected = _open() && (block.timestamp >= t1 || (!escrow.ready() && block.timestamp < readyBy));
        bool succeeded;
        // A stranger presents the locker's half: the payment must still go to the locker, not to msg.sender.
        VM.prank(STRANGER);
        try escrow.refund(halfLocker) {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
    }

    /// @dev The claimer closes an open order that is not ready, at any time.
    function declineAction(uint8 time) external {
        _warp(time);
        bool expected = _open() && !escrow.ready();
        bool succeeded;
        VM.prank(provider);
        try escrow.decline() {
            succeeded = true;
        } catch {}
        _expect(expected, succeeded);
        if (succeeded) declined = true;
    }

    /// @dev After closing, anything forced in goes back to the locker. A stranger calls it, so a payee mix-up
    /// would move the surplus to the wrong address and show up in the conservation property.
    function rescueAction() external {
        VM.prank(STRANGER);
        try escrow.rescueStrayEth() {} catch {}
    }

    /// @dev ETH arriving while the order is open (a pre-funded predicted address or a forced transfer). The
    /// escrow must keep it out of the claim payout and let the locker recover it after close.
    function injectEthAction(uint256 value) external {
        value = value % 0.01 ether;
        if (value == 0 || address(this).balance < value) return;
        VM.deal(address(this), address(this).balance - value);
        VM.deal(address(escrow), address(escrow).balance + value);
        injectedEth += value;
    }

    /// @dev The fee recipient withdraws its credit. Before a claim there is nothing to withdraw and the call reverts.
    function vaultWithdrawAction() external {
        VM.prank(FEE_RECIPIENT);
        try vault.withdraw() {} catch {}
    }

    /// @dev Force ETH into a closed escrow, then rescue it to the locker. Before closing the action is a no-op.
    /// The balance is set through the cheatcode instead of `selfdestruct`, whose code-deleting behaviour is
    /// deprecated after Cancun and is unnecessary here.
    function strayEthAction() external {
        if (!escrow.claimed() && !escrow.refunded()) return;
        uint256 value = 0.0001 ether;
        if (address(this).balance < value) return;
        VM.deal(address(this), address(this).balance - value);
        VM.deal(address(escrow), address(escrow).balance + value);
        try escrow.rescueStrayEth() {} catch {}
    }

    /// @dev Give a closed escrow a token balance, then rescue the token to the locker.
    function strayTokenAction() external {
        if (!escrow.claimed() && !escrow.refunded()) return;
        strayToken.mint(address(escrow), 1 ether);
        try escrow.rescueToken(address(strayToken)) {} catch {}
    }

    /// @dev The birth guard: a second initialize must stop at AlreadyInitialized, not at DirectCall or WrongAmount.
    /// Fund the spoofed factory caller so every other birth condition can be met when the guard is missing.
    function reinitializeAction() external {
        VM.deal(address(factory), deposit);
        VM.prank(address(factory));
        try escrow.initialize{value: deposit}() {
            reinitializeRan = true;
            reinitializeExpected = false;
        } catch (bytes memory reason) {
            reinitializeRan = true;
            reinitializeExpected = reason.length >= 4 && bytes4(reason) == NinseiEscrow.AlreadyInitialized.selector;
        }
    }

    /// @dev A token whose transfer returns false must keep the rescue from looking successful.
    function badTokenAction() external {
        if (!escrow.claimed() && !escrow.refunded()) return;
        badToken.mint(address(escrow), 1 ether);
        try escrow.rescueToken(address(badToken)) {} catch {}
    }

    /// @dev Make the locker refuse the refund for one call, so the escrow's TransferFailed branch runs.
    function rejectRefundAction(uint8 time) external {
        if (escrow.claimed() || escrow.refunded()) return;
        _warp(time);
        rejectRefund = true;
        try escrow.refund(halfLocker) {} catch {}
        rejectRefund = false;
    }

    /// @dev The runtime code hash the factory recorded, used by the escrow's clone-shape check when this harness
    /// stands in for a factory in the bad-signature/bad-terms probes.
    function implementationCodeHash() external view returns (bytes32) {
        return factory.implementationCodeHash();
    }

    /// @dev The cashier source the escrow asks. Without it `initialize` stops at BadCashier before reaching the
    /// terms the BadTerms action is meant to exercise.
    function cashier() external view returns (address) {
        return address(vault);
    }

    /// @dev A clone whose quote was signed by the wrong key must stop at BadSignature in initialize().
    function badSignatureAction() external {
        OrderQuote.Quote memory bad = orderQuote;
        (uint8 v, bytes32 r, bytes32 s) = VM.sign(0xBAD, OrderQuote.digest(bad, address(this), block.chainid));
        address target = address(0xBADC0DE);
        VM.etch(target, _cloneRuntime(bad, r, s, v));
        try NinseiEscrow(payable(target)).initialize() {
            badSignatureRan = true;
            badSignatureExpected = false;
        } catch (bytes memory reason) {
            badSignatureRan = true;
            badSignatureExpected = reason.length >= 4 && bytes4(reason) == NinseiEscrow.BadSignature.selector;
        }
    }

    /// @dev The factory's salt reservation is global: a second quote with the same salt must stop at SaltAlreadyUsed.
    function saltReuseAction() external {
        try factory.createOrderAndFund{value: 1}(orderQuote, quoteSigR, quoteSigS, quoteSigV) {
            saltReuseRan = true;
            saltReuseExpected = false;
        } catch (bytes memory reason) {
            saltReuseRan = true;
            saltReuseExpected = reason.length >= 4 && bytes4(reason) == NinseiEscrowFactory.SaltAlreadyUsed.selector;
        }
    }

    /// @dev The implementation itself must refuse initialize with DirectCall, not read its own runtime tail.
    function directInitializeAction() external {
        try NinseiEscrow(payable(factory.implementation())).initialize() {
            directInitializeRan = true;
            directInitializeExpected = false;
        } catch (bytes memory reason) {
            directInitializeRan = true;
            directInitializeExpected = reason.length >= 4 && bytes4(reason) == NinseiEscrow.DirectCall.selector;
        }
    }

    /// @dev A signed clone with an empty claimer commitment must stop at BadTerms in initialize(). The action
    /// refreshes the deadlines so a fuzz run that warped far ahead still reaches the term guard, and records whether
    /// the refusal was the named one instead of swallowing every reason.
    function badTermsAction() external {
        OrderQuote.Quote memory bad = orderQuote;
        bad.commitHalfClaimer = bytes32(0);
        bad.readyBy = uint64(block.timestamp + 1 days);
        bad.t1 = uint64(block.timestamp + 2 days);
        bad.validUntil = uint64(block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = VM.sign(PROVIDER_KEY, OrderQuote.digest(bad, address(this), block.chainid));
        address target = address(0xBADC0DE);
        VM.etch(target, _cloneRuntime(bad, r, s, v));
        try NinseiEscrow(payable(target)).initialize() {
            badTermsRan = true;
            badTermsExpected = false;
        } catch (bytes memory reason) {
            badTermsRan = true;
            badTermsExpected = reason.length >= 4 && bytes4(reason) == NinseiEscrow.BadTerms.selector;
        }
    }

    // ---------------------------------------------------------------- the properties
    // Echidna reads the `echidna_` prefix; Medusa reads `property_`. They are aliases of one body.

    /// @notice Every mark, claim, refund and decline succeeded exactly when the order's state and the clock allowed it.
    function echidna_windows_are_exact() public view returns (bool) {
        return windowsExact;
    }

    /// @notice A closed order cannot be both claimed and refunded.
    function echidna_outcomes_are_exclusive() public view returns (bool) {
        return !(escrow.claimed() && escrow.refunded());
    }

    /// @notice A wrong half never closes an order.
    function echidna_bad_half_never_closes() public view returns (bool) {
        return !badHalfClosed;
    }

    /// @notice A wrong signature never births an order.
    function echidna_bad_signature_is_exact() public view returns (bool) {
        return !badSignatureRan || badSignatureExpected;
    }

    /// @notice A repeated salt never creates a second order.
    function echidna_salt_reuse_is_exact() public view returns (bool) {
        return !saltReuseRan || saltReuseExpected;
    }

    /// @notice The implementation refuses a direct initialize.
    function echidna_direct_initialize_is_exact() public view returns (bool) {
        return !directInitializeRan || directInitializeExpected;
    }

    /// @notice A clone refuses a second initialize with AlreadyInitialized.
    function echidna_reinitialize_is_exact() public view returns (bool) {
        return !reinitializeRan || reinitializeExpected;
    }

    /// @notice The BadTerms fuzz action actually reached BadTerms, not an earlier refusal such as BadCashier.
    function echidna_bad_terms_is_exact() public view returns (bool) {
        return !badTermsRan || badTermsExpected;
    }

    /// @notice A closed order keeps no ordinary deposit: only external surplus (tracked by `injectedEth`) may
    /// remain until the locker rescues it.
    function echidna_closed_order_is_empty() public view returns (bool) {
        if (!escrow.claimed() && !escrow.refunded()) return true;
        return address(escrow).balance <= injectedEth;
    }

    /// @notice Half publication matches the closing path: claim reveals the claimer's half; refund reveals the
    /// locker's half; decline reveals nothing; an open order reveals nothing.
    function echidna_half_publication_is_exact() public view returns (bool) {
        if (escrow.claimed()) {
            return escrow.revealedHalf() == halfClaimer && escrow.revealedByClaimer();
        }
        if (declined) {
            return escrow.revealedHalf() == bytes32(0) && !escrow.revealedByClaimer();
        }
        if (escrow.refunded()) {
            return escrow.revealedHalf() == halfLocker && !escrow.revealedByClaimer();
        }
        return escrow.revealedHalf() == bytes32(0) && !escrow.revealedByClaimer();
    }

    /// @notice The tip is always part of the payout, never an extra charge on the escrow.
    function echidna_tip_fits_the_payout() public view returns (bool) {
        uint256 payout = escrow.feeOnTop() ? escrow.amount() : escrow.amount() - escrow.fee();
        return escrow.claimTip() <= payout;
    }

    /// @notice No ETH is created or destroyed: escrow + vault credit + fee recipient + provider + harness is constant.
    function echidna_eth_is_conserved() public view returns (bool) {
        uint256 total = address(escrow).balance + vault.balanceOf(FEE_RECIPIENT) + FEE_RECIPIENT.balance
            + provider.balance + address(this).balance;
        return total == setUpBalance;
    }

    /// @notice The fee reaches the vault only on a claim, and exactly once. Withdrawal moves the credit to the
    /// recipient, so both places count as the same fee.
    function echidna_fee_only_after_claim() public view returns (bool) {
        uint256 held = vault.balanceOf(FEE_RECIPIENT) + FEE_RECIPIENT.balance;
        if (escrow.claimed()) return held == fee;
        return held == 0;
    }

    /// @notice The provider receives the payout once, on a claim, and nothing otherwise.
    function echidna_provider_paid_once() public view returns (bool) {
        if (!escrow.claimed()) return provider.balance == 0;
        // The harness sends the claim and is not the claimer, so it takes the tip; the provider receives the
        // rest of the payout exactly once.
        uint256 payout = escrow.feeOnTop() ? amount : amount - fee;
        return provider.balance == payout - claimTip;
    }

    /// @notice A refund or a decline returns the whole deposit to the locker; surplus injected after closing is
    /// still part of the same inventory and can be rescued to the locker.
    function echidna_locker_made_whole() public view returns (bool) {
        if (!escrow.refunded()) return true;
        return address(this).balance + address(escrow).balance == setUpBalance;
    }

    /// @notice The read surface used by clients and the watchtower. Reading it is not a money path, but the deep
    /// fuzzers should still execute these getters instead of leaving their source lines untouched.
    function echidna_surface_reads() public view returns (bool) {
        escrow.provider();
        escrow.quoteKey();
        escrow.registry();
        escrow.locker();
        escrow.commitHalfLocker();
        escrow.commitHalfClaimer();
        escrow.edPointLocker();
        escrow.edPointClaimer();
        escrow.edViewPointLocker();
        escrow.amount();
        escrow.readyBy();
        escrow.t1();
        escrow.fee();
        escrow.feeBps();
        escrow.claimTip();
        escrow.xmrAmount();
        escrow.salt();
        escrow.cashier();
        escrow.feeRecipient();
        escrow.nonce();
        escrow.revealedHalf();
        escrow.revealedByClaimer();
        escrow.termsHash();
        escrow.status();
        factory.implementation();
        factory.implementationCodeHash();
        factory.DOMAIN_SEPARATOR();
        factory.predict(orderQuote, quoteSigR, quoteSigS, quoteSigV);
        return true;
    }

    function property_surface_reads() external view returns (bool) {
        return echidna_surface_reads();
    }

    function property_windows_are_exact() external view returns (bool) {
        return echidna_windows_are_exact();
    }

    function property_outcomes_are_exclusive() external view returns (bool) {
        return echidna_outcomes_are_exclusive();
    }

    function property_bad_half_never_closes() external view returns (bool) {
        return echidna_bad_half_never_closes();
    }

    function property_bad_signature_is_exact() external view returns (bool) {
        return echidna_bad_signature_is_exact();
    }

    function property_salt_reuse_is_exact() external view returns (bool) {
        return echidna_salt_reuse_is_exact();
    }

    function property_direct_initialize_is_exact() external view returns (bool) {
        return echidna_direct_initialize_is_exact();
    }

    function property_reinitialize_is_exact() external view returns (bool) {
        return echidna_reinitialize_is_exact();
    }

    function property_bad_terms_is_exact() external view returns (bool) {
        return echidna_bad_terms_is_exact();
    }

    function property_closed_order_is_empty() external view returns (bool) {
        return echidna_closed_order_is_empty();
    }

    function property_half_publication_is_exact() external view returns (bool) {
        return echidna_half_publication_is_exact();
    }

    function property_tip_fits_the_payout() external view returns (bool) {
        return echidna_tip_fits_the_payout();
    }

    function property_eth_is_conserved() external view returns (bool) {
        return echidna_eth_is_conserved();
    }

    function property_fee_only_after_claim() external view returns (bool) {
        return echidna_fee_only_after_claim();
    }

    function property_provider_paid_once() external view returns (bool) {
        return echidna_provider_paid_once();
    }

    function property_locker_made_whole() external view returns (bool) {
        return echidna_locker_made_whole();
    }
}
