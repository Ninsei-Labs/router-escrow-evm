// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "../OrderQuote.sol";
import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {NinseiFeeVault} from "../NinseiFeeVault.sol";

/// @dev The cheat-code surface this check needs. As in the rest of the repository there is no forge-std dependency.
interface Vm {
    function deal(address who, uint256 amount) external;
    function warp(uint256 timestamp) external;
    function prank(address who) external;
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external pure returns (address);
    function readFile(string calldata path) external view returns (string memory);
    function parseBytes(string calldata data) external pure returns (bytes memory);
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
    function skip(bool skipTest) external;
    function expectRevert(bytes4 selector) external;
}

interface IOrder {
    error NotReady();
    error BadHalf();
    error TooEarly();
    error ClaimWindowClosed();
    error AlreadyClosed();
    error AlreadyReady();

    function funded() external view returns (bool);
    function ready() external view returns (bool);
    function claimed() external view returns (bool);
    function refunded() external view returns (bool);
    function revealedHalf() external view returns (bytes32);
    function revealedByClaimer() external view returns (bool);
    function status() external view returns (bool, bool, bool, uint256);
    function markReady() external;
    function claim(bytes32 halfClaimer) external;
    function refund(bytes32 halfLocker) external;
    function decline() external;
}

interface IVault {
    function balanceOf(address recipient) external view returns (uint256);
    function depositFor(address recipient) external payable;
    function withdraw() external;
}

/// @dev The registry the escrow calls at birth. It answers exactly one question, as the real one does.
contract DiffRegistry {
    mapping(address => address) private _providerOf;

    function setProviderOf(address key, address provider) external {
        _providerOf[key] = provider;
    }

    function providerOf(address key) external view returns (address) {
        return _providerOf[key];
    }
}

/// @dev The Fe constructor takes three tuples rather than 28 flat arguments: Fe's constructor ABI decoder has a
/// 16-field tuple limit, and the contract must still receive the whole signed quote at birth.
struct FeTermsA {
    address provider;
    address quote_key;
    address registry;
    address cashier;
    address locker;
    address claimer;
    uint256 amount;
    uint64 ready_by;
    uint64 t1;
    bytes32 salt;
    bytes32 commit_half_claimer;
    bytes32 ed_point_claimer;
    uint256 chain_id;
    uint16 fee_bps;
    uint256 fee;
}

struct FeTermsB {
    address fee_recipient;
    uint64 valid_until;
    uint256 nonce;
    uint256 xmr_amount;
    uint256 claim_tip;
    bytes32 commit_half_locker;
    bytes32 ed_point_locker;
    bytes32 ed_view_point_locker;
}

struct FeBirth {
    bytes32 sig_r;
    bytes32 sig_s;
    uint8 sig_v;
    address verifying_contract;
    address expected_cashier;
}

/// @dev The digest is computed in its own small contract: inlining the 24-word EIP-712 encoder into a test helper
/// with many locals pushes solc's legacy stack model over the limit even with viaIR.
contract QuoteSigner {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function sign(OrderQuote.Quote memory q, address verifyingContract)
        external
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        return VM.sign(
            0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d,
            OrderQuote.digest(q, verifyingContract, block.chainid)
        );
    }
}

/// @title FeDifferentialTest - the Solidity order and the standalone Fe model, driven by the same actions.
///
/// This is a TEST-ONLY comparison. The Fe contract is not the deployed escrow: it has no clone guard, no factory
/// and no registry implementation. The test gives both sides the same quote, registry, fee vault, clock, sender and
/// calldata, then compares the state transition and the money. The production Solidity path remains the real one.
contract FeDifferentialTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 private constant PROVIDER_PK = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;
    address payable private constant LOCKER = payable(address(0xA11CE));
    address payable private constant USER = payable(address(0xB0B));
    address payable private constant FEE_TO = payable(address(0xFEE));

    uint256 private constant AMOUNT = 1 ether;
    uint256 private constant FEE_BPS = 30;
    uint256 private constant FEE = AMOUNT * FEE_BPS / 10_000;
    uint256 private constant CLAIM_TIP = 0.001 ether;
    uint256 private constant XMR_AMOUNT = 500_000_000_000;

    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    bytes32 private constant HALF_CLAIMER = bytes32(uint256(0xfedcba9876543210));
    bytes32 private constant HALF_LOCKER = bytes32(uint256(0x0123456789abcdef));
    bytes32 private constant COMMIT_CLAIMER = 0xa96ba402ae8273e288246a9f6f18350bfffca8a7a803c4302a43f151961aca33;
    bytes32 private constant COMMIT_LOCKER = 0x51f8364c03d3f901c3e9416144057253ee4dcf5795cd0af380dc6b385e2c82e8;
    bytes32 private constant PT_LOCKER = keccak256("ed-point-locker");
    bytes32 private constant PT_CLAIMER = keccak256("ed-point-claimer");
    bytes32 private constant PT_VIEW_LOCKER = keccak256("ed-view-point-locker");

    address private provider;
    DiffRegistry private registry;
    NinseiEscrowFactory private factory;
    NinseiFeeVault private solCashier;
    QuoteSigner private signer;
    address private feCashier;
    uint64 private readyBy;
    uint64 private t1;
    uint256 private saltNonce;

    receive() external payable {}

    function setUp() public {
        if (!VM.envOr("FE_DIFFERENTIAL", false)) {
            VM.skip(true);
        }
        VM.deal(address(this), 100 ether);
        provider = VM.addr(PROVIDER_PK);
        registry = new DiffRegistry();
        registry.setProviderOf(provider, provider);
        factory = new NinseiEscrowFactory();
        solCashier = NinseiFeeVault(payable(factory.cashier()));
        signer = new QuoteSigner();
        feCashier = _deployFe("NinseiFeeVaultFe.bin", "", 0);
        readyBy = uint64(block.timestamp + 1_000);
        t1 = uint64(block.timestamp + 2_000);
    }

    function test_claim_matches() public {
        (IOrder sol, IOrder fe) = _open();

        VM.warp(uint256(readyBy) + 1);
        uint256 providerBefore = provider.balance;
        uint256 senderBefore = address(this).balance;

        sol.claim(HALF_CLAIMER);
        fe.claim(HALF_CLAIMER);

        _assertSameState(sol, fe);
        assertEq(provider.balance - providerBefore, 2 * (AMOUNT - CLAIM_TIP), "provider payout");
        assertEq(address(this).balance - senderBefore, 2 * CLAIM_TIP, "claim tip");
        assertEq(solCashier.balanceOf(FEE_TO), FEE, "solidity fee credit");
        assertEq(IVault(feCashier).balanceOf(FEE_TO), FEE, "fe fee credit");
    }

    function test_sell_claim_matches() public {
        (IOrder sol, IOrder fe) = _open(false);

        VM.warp(uint256(readyBy) + 1);
        uint256 claimerBefore = USER.balance;
        uint256 senderBefore = address(this).balance;

        sol.claim(HALF_CLAIMER);
        fe.claim(HALF_CLAIMER);

        _assertSameState(sol, fe);
        assertEq(USER.balance - claimerBefore, 2 * (AMOUNT - FEE - CLAIM_TIP), "seller payout");
        assertEq(address(this).balance - senderBefore, 2 * CLAIM_TIP, "sell claim tip");
        assertEq(solCashier.balanceOf(FEE_TO), FEE, "solidity sell fee");
        assertEq(IVault(feCashier).balanceOf(FEE_TO), FEE, "fe sell fee");
    }

    function test_refund_matches() public {
        (IOrder sol, IOrder fe) = _open();

        VM.warp(uint256(t1) + 1);
        uint256 lockerBefore = LOCKER.balance;

        sol.refund(HALF_LOCKER);
        fe.refund(HALF_LOCKER);

        _assertSameState(sol, fe);
        assertEq(LOCKER.balance - lockerBefore, 2 * (AMOUNT + FEE), "refund");
    }

    function test_decline_matches() public {
        (IOrder sol, IOrder fe) = _open();

        uint256 lockerBefore = LOCKER.balance;
        VM.prank(provider);
        sol.decline();
        VM.prank(provider);
        fe.decline();

        _assertSameState(sol, fe);
        assertEq(LOCKER.balance - lockerBefore, 2 * (AMOUNT + FEE), "decline refund");
    }

    function test_fee_vault_matches() public {
        NinseiFeeVault solidityVault = new NinseiFeeVault();
        address feVault = _deployFe("NinseiFeeVaultFe.bin", "", 0);

        IVault(address(solidityVault)).depositFor{value: 1 ether}(FEE_TO);
        IVault(feVault).depositFor{value: 1 ether}(FEE_TO);
        assertEq(solidityVault.balanceOf(FEE_TO), 1 ether, "solidity credit");
        assertEq(IVault(feVault).balanceOf(FEE_TO), 1 ether, "fe credit");

        uint256 beforeBalance = FEE_TO.balance;
        VM.prank(FEE_TO);
        solidityVault.withdraw();
        VM.prank(FEE_TO);
        IVault(feVault).withdraw();
        assertEq(FEE_TO.balance - beforeBalance, 2 ether, "both withdrawals");
    }

    function _open() internal returns (IOrder sol, IOrder fe) {
        return _open(true);
    }

    function _open(bool buy) internal returns (IOrder sol, IOrder fe) {
        sol = _openSolidity(buy);
        fe = _openFe(buy);
    }

    function _openSolidity(bool buy) internal returns (IOrder sol) {
        OrderQuote.Quote memory q = _quote(address(solCashier), buy);
        (uint8 v, bytes32 r, bytes32 s) = _sign(q);
        uint256 deposit = buy ? AMOUNT + FEE : AMOUNT;

        if (buy) {
            VM.deal(LOCKER, deposit);
            VM.prank(LOCKER);
        } else {
            VM.deal(provider, deposit);
            VM.prank(provider);
        }
        sol = IOrder(factory.createOrderAndFund{value: deposit}(q, r, s, v));
    }

    function _openFe(bool buy) internal returns (IOrder fe) {
        OrderQuote.Quote memory q = _quote(feCashier, buy);
        (uint8 v, bytes32 r, bytes32 s) = _sign(q);
        FeBirth memory birth =
            FeBirth({sig_r: r, sig_s: s, sig_v: v, verifying_contract: address(factory), expected_cashier: feCashier});
        uint256 deposit = buy ? AMOUNT + FEE : AMOUNT;
        fe = IOrder(_deployFe("NinseiEscrowFe.bin", abi.encode(_termsA(q), _termsB(q), birth), deposit));
    }

    function _sign(OrderQuote.Quote memory q) internal view returns (uint8, bytes32, bytes32) {
        return signer.sign(q, address(factory));
    }

    function test_refusals_match() public {
        (IOrder notReadySol, IOrder notReadyFe) = _open();
        (IOrder badHalfSol, IOrder badHalfFe) = _open();
        (IOrder tooEarlySol, IOrder tooEarlyFe) = _open();
        (IOrder lateSol, IOrder lateFe) = _open();
        (IOrder twiceSol, IOrder twiceFe) = _open();
        (IOrder readyDeclineSol, IOrder readyDeclineFe) = _open();

        VM.warp(uint256(readyBy) - 1);
        VM.expectRevert(IOrder.NotReady.selector);
        notReadySol.claim(HALF_CLAIMER);
        VM.expectRevert(IOrder.NotReady.selector);
        notReadyFe.claim(HALF_CLAIMER);

        VM.warp(uint256(readyBy) + 1);
        VM.expectRevert(IOrder.BadHalf.selector);
        badHalfSol.claim(HALF_LOCKER);
        VM.expectRevert(IOrder.BadHalf.selector);
        badHalfFe.claim(HALF_LOCKER);

        VM.expectRevert(IOrder.TooEarly.selector);
        tooEarlySol.refund(HALF_LOCKER);
        VM.expectRevert(IOrder.TooEarly.selector);
        tooEarlyFe.refund(HALF_LOCKER);

        VM.warp(uint256(t1) + 1);
        VM.expectRevert(IOrder.ClaimWindowClosed.selector);
        lateSol.claim(HALF_CLAIMER);
        VM.expectRevert(IOrder.ClaimWindowClosed.selector);
        lateFe.claim(HALF_CLAIMER);

        VM.warp(uint256(readyBy) + 1);
        twiceSol.claim(HALF_CLAIMER);
        twiceFe.claim(HALF_CLAIMER);
        VM.expectRevert(IOrder.AlreadyClosed.selector);
        twiceSol.claim(HALF_CLAIMER);
        VM.expectRevert(IOrder.AlreadyClosed.selector);
        twiceFe.claim(HALF_CLAIMER);

        VM.warp(uint256(readyBy) - 1);
        VM.prank(LOCKER);
        readyDeclineSol.markReady();
        VM.prank(LOCKER);
        readyDeclineFe.markReady();
        VM.expectRevert(IOrder.AlreadyReady.selector);
        VM.prank(provider);
        readyDeclineSol.decline();
        VM.expectRevert(IOrder.AlreadyReady.selector);
        VM.prank(provider);
        readyDeclineFe.decline();
    }

    function _termsA(OrderQuote.Quote memory q) internal pure returns (FeTermsA memory) {
        return FeTermsA({
            provider: q.provider,
            quote_key: q.quoteKey,
            registry: q.registry,
            cashier: q.cashier,
            locker: q.locker,
            claimer: q.claimer,
            amount: q.amount,
            ready_by: q.readyBy,
            t1: q.t1,
            salt: q.salt,
            commit_half_claimer: q.commitHalfClaimer,
            ed_point_claimer: q.edPointClaimer,
            chain_id: q.chainId,
            fee_bps: uint16(q.feeBps),
            fee: q.fee
        });
    }

    function _termsB(OrderQuote.Quote memory q) internal pure returns (FeTermsB memory) {
        return FeTermsB({
            fee_recipient: q.feeRecipient,
            valid_until: q.validUntil,
            nonce: q.nonce,
            xmr_amount: q.xmrAmount,
            claim_tip: q.claimTip,
            commit_half_locker: q.commitHalfLocker,
            ed_point_locker: q.edPointLocker,
            ed_view_point_locker: q.edViewPointLocker
        });
    }

    function _quote(address cashier, bool buy) internal returns (OrderQuote.Quote memory q) {
        q.provider = provider;
        q.quoteKey = provider;
        q.registry = address(registry);
        q.cashier = cashier;
        q.locker = buy ? LOCKER : provider;
        q.claimer = buy ? provider : USER;
        q.amount = AMOUNT;
        q.readyBy = readyBy;
        q.t1 = t1;
        q.salt = bytes32(uint256(0x1234) + saltNonce);
        saltNonce += 1;
        q.commitHalfClaimer = COMMIT_CLAIMER;
        q.edPointClaimer = PT_CLAIMER;
        q.chainId = block.chainid;
        q.feeBps = uint16(FEE_BPS);
        q.fee = FEE;
        q.feeRecipient = FEE_TO;
        q.validUntil = uint64(block.timestamp + 10_000);
        q.nonce = 1;
        q.xmrAmount = XMR_AMOUNT;
        q.claimTip = CLAIM_TIP;
        q.commitHalfLocker = COMMIT_LOCKER;
        q.edPointLocker = PT_LOCKER;
        q.edViewPointLocker = PT_VIEW_LOCKER;
    }

    function _deployFe(string memory artifact, bytes memory args, uint256 value) internal returns (address addr) {
        bytes memory initCode = VM.parseBytes(VM.readFile(string.concat("fe/out/", artifact)));
        bytes memory code = bytes.concat(initCode, args);
        assembly {
            addr := create(value, add(code, 0x20), mload(code))
        }
        require(addr != address(0), "Fe deployment failed");
    }

    function _assertSameState(IOrder sol, IOrder fe) internal view {
        (bool sf, bool sc, bool sr, uint256 sb) = sol.status();
        (bool ff, bool fc, bool fr, uint256 fb) = fe.status();
        assertEq(sf, ff, "funded");
        assertEq(sc, fc, "claimed");
        assertEq(sr, fr, "refunded");
        assertEq(sb, fb, "balance");
        assertEq(sol.revealedHalf(), fe.revealedHalf(), "revealed half");
        assertEq(sol.revealedByClaimer(), fe.revealedByClaimer(), "revealed by");
    }

    function assertEq(uint256 a, uint256 b, string memory what) internal pure {
        require(a == b, what);
    }

    function assertEq(bool a, bool b, string memory what) internal pure {
        require(a == b, what);
    }

    function assertEq(bytes32 a, bytes32 b, string memory what) internal pure {
        require(a == b, what);
    }
}
