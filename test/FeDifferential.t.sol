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
    function expectRevert(bytes calldata reason) external;

    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

interface IOrder {
    error NotReady();
    error BadHalf();
    error TooEarly();
    error ClaimWindowClosed();
    error AlreadyClosed();
    error AlreadyReady();
    error NothingToRescue();
    error NotClosed();
    error BadToken();
    error BadSignature();
    error BadTerms();
    error BadCashier();
    error BadRegistry();
    error WrongProvider();
    error QuoteExpired();
    error BadChain();
    error BadFee();
    error CannotTellWhoPays();
    error WrongAmount(uint256 expected, uint256 got);
    error FeeTooHigh(uint256 bps);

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
    function rescueStrayEth() external;
    function rescueToken(address token) external;
}

interface IVault {
    error ZeroRecipient();
    error NothingToWithdraw();
    error TransferFailed();

    function balanceOf(address recipient) external view returns (uint256);
    function depositFor(address recipient) external payable;
    function withdraw() external;
}

/// @dev A minimal ERC-20 for the rescue comparison: exactly `balanceOf` and `transfer`.
contract DiffToken {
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

/// @dev A recipient that refuses native ETH, used for the vault's failed-withdrawal path.
contract RefusingRecipient {
    function depositFor(address) external payable {}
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

/// @dev A registry whose staticcall succeeds but returns less than one word. Both escrows must treat the malformed
/// answer as `BadRegistry`, not as a provider.
contract ShortRegistry {
    fallback() external {
        assembly {
            return(0, 16)
        }
    }
}

/// @dev A registry whose staticcall fails outright.
contract RevertingRegistry {
    fallback() external {
        revert();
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
        return signWith(q, verifyingContract, 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d);
    }

    function signWith(OrderQuote.Quote memory q, address verifyingContract, uint256 privateKey)
        public
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        return VM.sign(privateKey, OrderQuote.digest(q, verifyingContract, block.chainid));
    }
}

/// @dev `CREATE` returns zero on a constructor revert and leaves the revert data in the return-data buffer. This
/// helper bubbles that data, so the Fe constructor's named refusal can be checked with the same selector as the
/// Solidity factory's.
contract FeDeployer {
    function deploy(bytes memory initCode, bytes memory args, uint256 value) external payable returns (address addr) {
        bytes memory code = bytes.concat(initCode, args);
        assembly {
            addr := create(value, add(code, 0x20), mload(code))
        }
        if (addr == address(0)) {
            assembly {
                let size := returndatasize()
                returndatacopy(0, 0, size)
                revert(0, size)
            }
        }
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
    bytes32 private constant READY_TOPIC = keccak256("Ready(address)");
    bytes32 private constant HALF_TOPIC = keccak256("HalfRevealed(bytes32,bool)");
    bytes32 private constant DECLINED_TOPIC = keccak256("Declined(address)");
    address private constant OTHER_PROVIDER = address(0xBAD);

    address private provider;
    DiffRegistry private registry;
    NinseiEscrowFactory private factory;
    NinseiFeeVault private solCashier;
    QuoteSigner private signer;
    FeDeployer private deployer;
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
        deployer = new FeDeployer();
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

    function test_ready_then_claim_before_ready_by_matches() public {
        (IOrder sol, IOrder fe) = _open();

        VM.warp(uint256(readyBy) - 1);
        VM.prank(LOCKER);
        sol.markReady();
        VM.prank(LOCKER);
        fe.markReady();

        uint256 providerBefore = provider.balance;
        uint256 senderBefore = address(this).balance;
        sol.claim(HALF_CLAIMER);
        fe.claim(HALF_CLAIMER);

        _assertSameState(sol, fe);
        assertEq(provider.balance - providerBefore, 2 * (AMOUNT - CLAIM_TIP), "ready claim payout");
        assertEq(address(this).balance - senderBefore, 2 * CLAIM_TIP, "ready claim tip");
    }

    function test_ready_then_refund_before_ready_by_matches() public {
        (IOrder sol, IOrder fe) = _open();

        VM.warp(uint256(readyBy) - 1);
        VM.prank(LOCKER);
        sol.markReady();
        VM.prank(LOCKER);
        fe.markReady();

        VM.expectRevert(IOrder.TooEarly.selector);
        sol.refund(HALF_LOCKER);
        VM.expectRevert(IOrder.TooEarly.selector);
        fe.refund(HALF_LOCKER);
    }

    function test_rescue_paths_match() public {
        (IOrder sol, IOrder fe) = _open();
        VM.warp(uint256(t1) + 1);
        sol.refund(HALF_LOCKER);
        fe.refund(HALF_LOCKER);

        VM.deal(address(sol), 0.1 ether);
        VM.deal(address(fe), 0.1 ether);
        uint256 lockerBefore = LOCKER.balance;
        sol.rescueStrayEth();
        fe.rescueStrayEth();
        assertEq(LOCKER.balance - lockerBefore, 0.2 ether, "stray ETH rescue");

        DiffToken token = new DiffToken();
        token.mint(address(sol), 7 ether);
        token.mint(address(fe), 7 ether);
        sol.rescueToken(address(token));
        fe.rescueToken(address(token));
        assertEq(token.balanceOf(LOCKER), 14 ether, "stray token rescue");
        assertEq(token.balanceOf(address(sol)), 0, "solidity token cleared");
        assertEq(token.balanceOf(address(fe)), 0, "fe token cleared");

        VM.expectRevert(IOrder.NothingToRescue.selector);
        sol.rescueStrayEth();
        VM.expectRevert(IOrder.NothingToRescue.selector);
        fe.rescueStrayEth();
    }

    function test_fee_vault_refusals_match() public {
        NinseiFeeVault solidityVault = new NinseiFeeVault();
        address feVault = _deployFe("NinseiFeeVaultFe.bin", "", 0);

        VM.expectRevert(IVault.ZeroRecipient.selector);
        IVault(address(solidityVault)).depositFor{value: 1 ether}(address(0));
        VM.expectRevert(IVault.ZeroRecipient.selector);
        IVault(feVault).depositFor{value: 1 ether}(address(0));

        VM.expectRevert(IVault.NothingToWithdraw.selector);
        IVault(address(solidityVault)).withdraw();
        VM.expectRevert(IVault.NothingToWithdraw.selector);
        IVault(feVault).withdraw();

        RefusingRecipient refusing = new RefusingRecipient();
        IVault(address(solidityVault)).depositFor{value: 1 ether}(address(refusing));
        IVault(feVault).depositFor{value: 1 ether}(address(refusing));
        VM.expectRevert(IVault.TransferFailed.selector);
        VM.prank(address(refusing));
        solidityVault.withdraw();
        VM.expectRevert(IVault.TransferFailed.selector);
        VM.prank(address(refusing));
        IVault(feVault).withdraw();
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

    function test_events_match() public {
        (IOrder sol, IOrder fe) = _open();
        (IOrder declinedSol, IOrder declinedFe) = _open();

        VM.warp(uint256(readyBy) - 1);
        VM.recordLogs();
        VM.prank(LOCKER);
        sol.markReady();
        Vm.Log[] memory solReady = VM.getRecordedLogs();
        VM.recordLogs();
        VM.prank(LOCKER);
        fe.markReady();
        Vm.Log[] memory feReady = VM.getRecordedLogs();
        _assertEvent(solReady, feReady, address(sol), address(fe), READY_TOPIC);

        VM.warp(uint256(readyBy) + 1);
        VM.recordLogs();
        sol.claim(HALF_CLAIMER);
        Vm.Log[] memory solClaim = VM.getRecordedLogs();
        VM.recordLogs();
        fe.claim(HALF_CLAIMER);
        Vm.Log[] memory feClaim = VM.getRecordedLogs();
        _assertEvent(solClaim, feClaim, address(sol), address(fe), HALF_TOPIC);

        VM.warp(uint256(readyBy) - 1);
        VM.recordLogs();
        VM.prank(provider);
        declinedSol.decline();
        Vm.Log[] memory solDeclined = VM.getRecordedLogs();
        VM.recordLogs();
        VM.prank(provider);
        declinedFe.decline();
        Vm.Log[] memory feDeclined = VM.getRecordedLogs();
        _assertEvent(solDeclined, feDeclined, address(declinedSol), address(declinedFe), DECLINED_TOPIC);
    }

    function _assertEvent(
        Vm.Log[] memory solLogs,
        Vm.Log[] memory feLogs,
        address solEmitter,
        address feEmitter,
        bytes32 topic0
    ) internal pure {
        Vm.Log[] memory a = _filtered(solLogs, solEmitter, topic0);
        Vm.Log[] memory b = _filtered(feLogs, feEmitter, topic0);
        require(a.length == 1 && b.length == 1, "one event on each side");
        require(a[0].topics.length == b[0].topics.length, "topic count");
        for (uint256 i = 0; i < a[0].topics.length; i++) {
            assertEq(a[0].topics[i], b[0].topics[i], "event topic");
        }
        assertEq(keccak256(a[0].data), keccak256(b[0].data), "event data");
    }

    function _filtered(Vm.Log[] memory logs, address emitter, bytes32 topic0)
        internal
        pure
        returns (Vm.Log[] memory out)
    {
        uint256 count;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                count++;
            }
        }
        out = new Vm.Log[](count);
        uint256 cursor;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                out[cursor++] = logs[i];
            }
        }
    }

    function test_birth_matrix_matches() public {
        OrderQuote.Quote memory q = _quote(address(solCashier), true);
        uint256 value = AMOUNT + FEE;

        _birthReverts(q, value, abi.encodeWithSelector(IOrder.BadSignature.selector), uint256(0xBAD));

        registry.setProviderOf(provider, OTHER_PROVIDER);
        _birthReverts(q, value, abi.encodeWithSelector(IOrder.WrongProvider.selector), PROVIDER_PK);
        registry.setProviderOf(provider, provider);

        OrderQuote.Quote memory expired = _quote(address(solCashier), true);
        expired.validUntil = uint64(block.timestamp - 1);
        _birthReverts(expired, value, abi.encodeWithSelector(IOrder.QuoteExpired.selector), PROVIDER_PK);

        OrderQuote.Quote memory wrongChain = _quote(address(solCashier), true);
        wrongChain.chainId = block.chainid + 1;
        _birthReverts(wrongChain, value, abi.encodeWithSelector(IOrder.BadChain.selector), PROVIDER_PK);

        OrderQuote.Quote memory noRegistry = _quote(address(solCashier), true);
        noRegistry.registry = address(0);
        _birthReverts(noRegistry, value, abi.encodeWithSelector(IOrder.BadRegistry.selector), PROVIDER_PK);

        OrderQuote.Quote memory shortRegistry = _quote(address(solCashier), true);
        shortRegistry.registry = address(new ShortRegistry());
        _birthReverts(shortRegistry, value, abi.encodeWithSelector(IOrder.BadRegistry.selector), PROVIDER_PK);

        OrderQuote.Quote memory revertingRegistry = _quote(address(solCashier), true);
        revertingRegistry.registry = address(new RevertingRegistry());
        _birthReverts(revertingRegistry, value, abi.encodeWithSelector(IOrder.BadRegistry.selector), PROVIDER_PK);

        OrderQuote.Quote memory noCashier = _quote(address(0), true);
        _birthReverts(noCashier, value, abi.encodeWithSelector(IOrder.BadCashier.selector), PROVIDER_PK);

        OrderQuote.Quote memory wrongCashier = _quote(OTHER_PROVIDER, true);
        _birthReverts(wrongCashier, value, abi.encodeWithSelector(IOrder.BadCashier.selector), PROVIDER_PK, false);

        OrderQuote.Quote memory highFee = _quote(address(solCashier), true);
        highFee.feeBps = 201;
        highFee.fee = AMOUNT * 201 / 10_000;
        _birthReverts(highFee, value, abi.encodeWithSelector(IOrder.FeeTooHigh.selector, uint256(201)), PROVIDER_PK);

        OrderQuote.Quote memory badFee = _quote(address(solCashier), true);
        badFee.fee = FEE + 1;
        _birthReverts(badFee, value, abi.encodeWithSelector(IOrder.BadFee.selector), PROVIDER_PK);

        OrderQuote.Quote memory lowFee = _quote(address(solCashier), true);
        lowFee.fee = FEE - 1;
        _birthReverts(lowFee, value, abi.encodeWithSelector(IOrder.BadFee.selector), PROVIDER_PK);

        OrderQuote.Quote memory lateBirth = _quote(address(solCashier), true);
        lateBirth.readyBy = uint64(block.timestamp);
        _birthReverts(lateBirth, value, abi.encodeWithSelector(IOrder.BadTerms.selector), PROVIDER_PK);

        OrderQuote.Quote memory noDirection = _quote(address(solCashier), true);
        noDirection.claimer = USER;
        _birthReverts(noDirection, value, abi.encodeWithSelector(IOrder.CannotTellWhoPays.selector), PROVIDER_PK);

        OrderQuote.Quote memory wrongAmount = _quote(address(solCashier), true);
        _birthReverts(
            wrongAmount, value - 1, abi.encodeWithSelector(IOrder.WrongAmount.selector, value, value - 1), PROVIDER_PK
        );
        _birthReverts(
            wrongAmount, value + 1, abi.encodeWithSelector(IOrder.WrongAmount.selector, value, value + 1), PROVIDER_PK
        );

        OrderQuote.Quote memory sell = _quote(address(solCashier), false);
        _birthReverts(
            sell, AMOUNT - 1, abi.encodeWithSelector(IOrder.WrongAmount.selector, AMOUNT, AMOUNT - 1), PROVIDER_PK
        );
    }

    function test_birth_boundaries_match() public {
        OrderQuote.Quote memory q = _quote(address(solCashier), true);
        q.validUntil = uint64(block.timestamp);
        IOrder sol = _openSolidityWith(q, true);
        OrderQuote.Quote memory qFe = q;
        qFe.cashier = feCashier;
        _assertSameState(sol, _openFeWith(qFe));

        q = _quote(address(solCashier), true);
        q.feeBps = 200;
        q.fee = AMOUNT * 200 / 10_000;
        sol = _openSolidityWith(q, true);
        qFe = q;
        qFe.cashier = feCashier;
        _assertSameState(sol, _openFeWith(qFe));
    }

    function _birthReverts(OrderQuote.Quote memory q, uint256 value, bytes memory expected, uint256 privateKey)
        internal
    {
        _birthReverts(q, value, expected, privateKey, true);
    }

    function _birthReverts(
        OrderQuote.Quote memory q,
        uint256 value,
        bytes memory expected,
        uint256 privateKey,
        bool mapCashier
    ) internal {
        (uint8 v, bytes32 r, bytes32 s) = signer.signWith(q, address(factory), privateKey);

        VM.deal(q.locker, value);
        VM.expectRevert(expected);
        VM.prank(q.locker);
        factory.createOrderAndFund{value: value}(q, r, s, v);

        // The Fe escrow is not a factory clone: its quote names the test vault directly. Keep every mutated field,
        // including a deliberately zero or wrong cashier, and re-sign the Fe quote with its own cashier.
        address originalCashier = q.cashier;
        OrderQuote.Quote memory qFe = q;
        if (mapCashier && originalCashier != address(0)) {
            qFe.cashier = feCashier;
        }
        (uint8 vFe, bytes32 rFe, bytes32 sFe) = signer.signWith(qFe, address(factory), privateKey);

        VM.expectRevert(expected);
        deployer.deploy{value: value}(_feInitCode(), _feArgs(qFe, vFe, rFe, sFe), value);

        // Memory structs alias on assignment: changing `qFe.cashier` also changes `q.cashier`. Put the original
        // back so the next case in the matrix starts from the value it was signed with.
        q.cashier = originalCashier;
    }

    function _open() internal returns (IOrder sol, IOrder fe) {
        return _open(true);
    }

    function _open(bool buy) internal returns (IOrder sol, IOrder fe) {
        sol = _openSolidity(buy);
        fe = _openFe(buy);
    }

    function _openSolidity(bool buy) internal returns (IOrder sol) {
        return _openSolidityWith(_quote(address(solCashier), buy), buy);
    }

    function _openSolidityWith(OrderQuote.Quote memory q, bool buy) internal returns (IOrder sol) {
        (uint8 v, bytes32 r, bytes32 s) = _sign(q);
        uint256 deposit = buy ? q.amount + q.fee : q.amount;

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
        return _openFeWith(_quote(feCashier, buy));
    }

    function _openFeWith(OrderQuote.Quote memory q) internal returns (IOrder fe) {
        (uint8 v, bytes32 r, bytes32 s) = _sign(q);
        uint256 deposit = q.claimer == q.provider ? q.amount + q.fee : q.amount;
        fe = IOrder(_deployFe("NinseiEscrowFe.bin", _feArgs(q, v, r, s), deposit));
    }

    function _feArgs(OrderQuote.Quote memory q, uint8 v, bytes32 r, bytes32 s) internal view returns (bytes memory) {
        FeBirth memory birth =
            FeBirth({sig_r: r, sig_s: s, sig_v: v, verifying_contract: address(factory), expected_cashier: feCashier});
        return abi.encode(_termsA(q), _termsB(q), birth);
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

    function _feInitCode() internal view returns (bytes memory) {
        return VM.parseBytes(VM.readFile("fe/out/NinseiEscrowFe.bin"));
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
