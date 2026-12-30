// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrow} from "../NinseiEscrow.sol";
import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {NinseiFeeVault} from "../NinseiFeeVault.sol";
import {NinseiMakerRegistry} from "../NinseiMakerRegistry.sol";
import {OrderQuote} from "../OrderQuote.sol";
import {ReentrantFeeRecipient} from "./helpers/ReentrantFeeRecipient.sol";

/// @dev A minimal Foundry cheat-code interface. Declared here rather than taken from forge-std, deliberately:
/// the "zero dependencies" rule applies to the tests too - an extra submodule in the repository is not needed.
interface Vm {
    function deal(address who, uint256 amount) external;
    /// @dev Fuzz inputs are clamped to the range the contract can actually see.
    function bound(uint256 x, uint256 min, uint256 max) external pure returns (uint256);
    function warp(uint256 timestamp) external;
    function prank(address who) external;
    /// @dev Needed where what matters is not "it reverted" but the EXACT reason for the refusal.
    function expectRevert(bytes4 selector) external;
    /// @dev A quote signature in the test: the maker key, the EIP-712 digest -> (v, r, s). This is the
    /// exact return order Foundry uses.
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
    /// @dev The key's address. Needed so the address is not printed next to the key and the two cannot drift apart.
    function addr(uint256 privateKey) external pure returns (address);
    /// @dev Needed to point a factory at a foreign/codeless implementation to prove correction 2.
    function store(address target, bytes32 slot, bytes32 value) external;
    /// @dev Needed to plant a hand-crafted clone runtime for the clone-shape checks.
    function etch(address who, bytes calldata code) external;
    /// @dev Needed to pin that a decline emits `Declined(claimer)` and not some other log.
    function expectEmit(bool checkTopic1, bool checkTopic2, bool checkTopic3, bool checkData) external;

    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    /// @dev Read the logs an order creation emitted, so a new event field is checked rather than assumed.
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

/// @dev A REGISTRY STAND-IN: answers `providerOf(key)` and nothing else. The escrow does not "know" registries,
/// so in the checks it talks to this contract exactly as it would to a real one: the same single call.
contract TestRegistry {
    mapping(address => address) private _providerOf;

    function setProviderOf(address key, address provider) external {
        _providerOf[key] = provider;
    }

    function providerOf(address key) external view returns (address) {
        return _providerOf[key];
    }
}

/// @dev The attacker: they are the `claimer`, receive the ETH, and at that moment try to reenter the contract.
/// A repeated claim must be rejected: nobody may take twice. They are not the key owner - the quote names them,
/// while a delegated key signs it (see testReentrantClaimerCannotTakeTwice).
contract ReentrantClaimer {
    NinseiEscrow public escrow;
    bytes32 public half;
    bool public claimAgainReverted;
    bool private entered;

    function setEscrow(NinseiEscrow escrow_) external {
        escrow = escrow_;
    }

    function setHalf(bytes32 half_) external {
        half = half_;
    }

    receive() external payable {
        if (entered) return;
        entered = true;
        try escrow.claim(half) {
            claimAgainReverted = false;
        } catch {
            claimAgainReverted = true;
        }
    }
}

/// @dev A recipient that does NOT accept the native asset: neither `receive()` nor `fallback()`.
/// It checks boundary I9 from the audit and doc 52 §13: the transfer is a `call` with an `ok` check, so such a
/// recipient halts settlement - if paying them DIRECTLY. That is exactly why the fee goes to the cashier.
contract RefusingTaker {}

/// @dev A fee recipient that cannot receive ETH at its own address but can make a call to the vault. It proves
/// the recipient-controlled withdrawal recovery path: only the credited address may call `withdrawTo`, and only
/// its own credit moves.
contract NonReceivingFeeRecipient {
    NinseiFeeVault public immutable vault;

    constructor(NinseiFeeVault vault_) {
        vault = vault_;
    }

    function withdrawTo(address payable to) external {
        vault.withdrawTo(to);
    }

    function withdraw() external {
        vault.withdraw();
    }
}

/// @dev A claimer contract that tries to rescue the remaining escrow balance from inside the payout callback.
/// The claim has already marked itself claimed, so the rescue succeeds and drains the fee; the later fee credit
/// then fails and the whole claim must revert, leaving the order open.
contract ReentrantRescuer {
    NinseiEscrow public escrow;
    bool public rescueAttempted;
    bool public rescueSucceeded;

    function setEscrow(NinseiEscrow escrow_) external {
        escrow = escrow_;
    }

    receive() external payable {
        if (rescueAttempted) return;
        rescueAttempted = true;
        try escrow.rescueStrayEth() {
            rescueSucceeded = true;
        } catch {}
    }
}

/// @dev A CLAIM SENDER THAT REFUSES THE TIP. The tip goes to `msg.sender`, not to the claimer; a contract without
/// `receive()` makes the tip transfer fail, and the whole claim must revert, leaving the order open.
contract RefusingTipSender {
    function claim(NinseiEscrow escrow, bytes32 half) external {
        escrow.claim(half);
    }
}

/// @dev A CLAIM SENDER THAT RE-ENTERS FROM THE TIP CALLBACK. `claimed` is set before the tip is sent, so the
/// inner claim must hit `AlreadyClosed`; the outer claim still pays the claimer and takes exactly one tip.
contract ReentrantTipSender {
    NinseiEscrow public escrow;
    bytes32 public half;
    bool public innerReverted;
    bool private entered;

    function claim(NinseiEscrow escrow_, bytes32 half_) external {
        escrow = escrow_;
        half = half_;
        escrow_.claim(half_);
    }

    receive() external payable {
        if (entered) return;
        entered = true;
        try escrow.claim(half) {
            innerReverted = false;
        } catch {
            innerReverted = true;
        }
    }
}

/// @dev A TWIN cashier (#122): it HAS `depositFor`, but the code is different and the call REVERTS. It is exactly
/// with such a cashier that a depositor broke the maker's `claim`: the failed transaction carried the half in the
/// calldata, the other side assembled the key and took the XMR, and the ETH was returned via `refund`. The escrow
/// must reject it by code hash.
contract RevertingCashier {
    function depositFor(address) external payable {
        revert("this cashier always reverts");
    }
}

/// @dev A minimal ERC-20 for testing the TOKEN rescue function: exactly what it calls - `balanceOf` and `transfer`.
/// No external libraries: the tests, like the contract, have zero dependencies.
contract TestToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (balanceOf[msg.sender] < amount) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A token that re-enters the escrow from its own `transfer`. The escrow is already closed when tokens are
/// rescued; the callback tries every money path anyway and records whether any of them unexpectedly succeeded.
contract ReentrantToken {
    mapping(address => uint256) public balanceOf;
    NinseiEscrow public target;
    bool private entered;
    bool public unexpectedSuccess;
    uint256 public transferCount;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setTarget(NinseiEscrow target_) external {
        target = target_;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (balanceOf[msg.sender] < amount) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        transferCount += 1;
        if (!entered && address(target) != address(0)) {
            entered = true;
            if (_tryClaim()) unexpectedSuccess = true;
            if (_tryRefund()) unexpectedSuccess = true;
            if (_tryStrayEth()) unexpectedSuccess = true;
            if (_tryRescueToken()) unexpectedSuccess = true;
        }
        return true;
    }

    function _tryClaim() private returns (bool) {
        try target.claim(bytes32(uint256(0xBAD))) {
            return true;
        } catch {
            return false;
        }
    }

    function _tryRefund() private returns (bool) {
        try target.refund(bytes32(uint256(0xBAD))) {
            return true;
        } catch {
            return false;
        }
    }

    function _tryStrayEth() private returns (bool) {
        try target.rescueStrayEth() {
            return true;
        } catch {
            return false;
        }
    }

    function _tryRescueToken() private returns (bool) {
        try target.rescueToken(address(this)) {
            return true;
        } catch {
            return false;
        }
    }
}

/// @dev A token that LIES: `transfer` answers `false` instead of transferring. The rescue must treat that as a
/// refusal - otherwise it would declare success while sending nothing.
contract LyingToken {
    function balanceOf(address) external pure returns (uint256) {
        return 1 ether;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

/// @dev `balanceOf` exists but `transfer` does not at all: the call hits a missing selector (revert), and that
/// too is a refusal, not silence.
contract TokenWithoutTransfer {
    function balanceOf(address) external pure returns (uint256) {
        return 1 ether;
    }
}

/// @dev A standard ERC-20 with approve/transfer/transferFrom for the token-funded entry. It has no fee on
/// transfer, so the factory's before/after balance checks can pin the exact token amount taken and returned.
contract FundingToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public nonces;
    bool public refuseApprove;
    bool public transferFromFee;
    bool public stickyDustTransfer;

    function setRefuseApprove(bool value) external {
        refuseApprove = value;
    }

    function setTransferFromFee(bool value) external {
        transferFromFee = value;
    }

    function setStickyDustTransfer(bool value) external {
        stickyDustTransfer = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (refuseApprove) return false;
        allowance[msg.sender][spender] = amount;
        return true;
    }

    /// @dev Test-only siphon used to make the factory's post-swap balance fall below its starting point.
    function drainFrom(address from, uint256 amount) external {
        require(balanceOf[from] >= amount, "drain");
        balanceOf[from] -= amount;
        balanceOf[address(this)] += amount;
    }

    function permitDigest(address owner, address spender, uint256 value, uint256 deadline)
        external
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(owner, spender, value, nonces[owner], deadline));
    }

    /// @dev A minimal EIP-2612-shaped permit: the same selector and argument order the factory calls. The
    /// signature is over a test digest, not the token's real EIP-712 domain, because this mock is not a token
    /// implementation; the factory's side - selector, owner, spender, value, deadline and failure path - is real.
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(block.timestamp <= deadline, "permit expired");
        bytes32 digest = keccak256(abi.encode(owner, spender, value, nonces[owner]++, deadline));
        require(ecrecover(digest, v, r, s) == owner, "permit sig");
        allowance[owner][spender] = value;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (balanceOf[msg.sender] < amount) return false;
        uint256 moved = stickyDustTransfer && amount > 0 ? amount - 1 : amount;
        balanceOf[msg.sender] -= moved;
        balanceOf[to] += moved;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount || balanceOf[from] < amount) return false;
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        uint256 fee = transferFromFee ? 1 : 0;
        balanceOf[to] += amount - fee;
        balanceOf[address(this)] += fee;
        return true;
    }
}

/// @dev The wrapped native stand-in: the router mints its balance to the factory, and `withdraw` sends the
/// unwrapped native coin back to the factory exactly as WETH9 does.
contract FundingWeth {
    mapping(address => uint256) public balanceOf;
    bool public refuseWithdraw;
    int256 public withdrawDelta;

    receive() external payable {}

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setRefuseWithdraw(bool value) external {
        refuseWithdraw = value;
    }

    function setWithdrawDelta(int256 value) external {
        withdrawDelta = value;
    }

    function withdraw(uint256 amount) external {
        require(!refuseWithdraw, "withdraw refused");
        require(balanceOf[msg.sender] >= amount, "weth balance");
        balanceOf[msg.sender] -= amount;
        int256 sent = int256(amount) + withdrawDelta;
        require(sent >= 0 && uint256(sent) <= address(this).balance, "eth balance");
        (bool ok,) = payable(msg.sender).call{value: uint256(sent)}("");
        require(ok, "eth send");
    }
}

/// @dev WETH9's own `withdraw` uses `transfer`, which gives the recipient only the 2300-gas stipend. The
/// factory's `receive()` must stay within that stipend; this fixture fails if it grows beyond it.
contract FundingWethStipend {
    mapping(address => uint256) public balanceOf;

    receive() external payable {}

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function withdraw(uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "weth balance");
        balanceOf[msg.sender] -= amount;
        payable(msg.sender).transfer(amount);
    }
}

/// @dev A SwapRouter02 stand-in for the exact-output leg. It pulls only `usedIn` from the factory (as the
/// router's callback does on the real contract) and mints the exact wrapped-native output to the recipient.
/// It can refuse the swap or call the factory back during the swap to exercise the atomic rollback and lock.
contract FundingRouter {
    struct Params {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    uint256 public usedIn;
    uint256 public reportedUsedIn;
    uint256 public siphonAmount;
    bool public refuse;
    address public lastTokenIn;
    address public lastTokenOut;
    uint24 public lastFee;
    address public lastRecipient;
    uint256 public lastAmountOut;
    uint256 public lastAmountInMaximum;
    address public reenterTarget;
    bytes public reenterData;
    bool public reenterCalled;
    bool public reenterOk;
    bytes4 public reenterSelector;

    function setUsedIn(uint256 value) external {
        usedIn = value;
    }

    function setReportedUsedIn(uint256 value) external {
        reportedUsedIn = value;
    }

    function setSiphonAmount(uint256 value) external {
        siphonAmount = value;
    }

    function setRefuse(bool value) external {
        refuse = value;
    }

    function setReenter(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function exactOutputSingle(Params calldata params) external payable returns (uint256) {
        require(!refuse, "router refused");
        require(params.amountInMaximum >= usedIn, "cap");
        require(FundingToken(params.tokenIn).transferFrom(msg.sender, address(this), usedIn), "pull");
        if (siphonAmount > 0) FundingToken(params.tokenIn).drainFrom(msg.sender, siphonAmount);
        lastTokenIn = params.tokenIn;
        lastTokenOut = params.tokenOut;
        lastFee = params.fee;
        lastRecipient = params.recipient;
        lastAmountOut = params.amountOut;
        lastAmountInMaximum = params.amountInMaximum;
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory reply) = reenterTarget.call(reenterData);
            reenterCalled = true;
            reenterOk = ok;
            bytes4 selector;
            assembly ("memory-safe") {
                selector := mload(add(reply, 32))
            }
            reenterSelector = selector;
        }
        FundingWeth(payable(params.tokenOut)).mint(params.recipient, params.amountOut);
        return reportedUsedIn > 0 ? reportedUsedIn : usedIn;
    }
}

contract NinseiEscrowTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    /// @dev A mirror of `NinseiEscrow.Declined`, emitted in a test to pin that the escrow emits it.
    event Declined(address indexed claimer);

    /// @dev The provider's (maker's) wallet: also the quote signer in the solo case. The key is the same as in
    /// the fixed viem-computed signature vector below.
    uint256 private constant PROVIDER_PK = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;
    /// @dev A separate user key for the EIP-2612 permit tests; the user is the quoted locker and signs both the
    /// token permit and nothing else.
    uint256 private constant PERMIT_PK = 0x1111111111111111111111111111111111111111111111111111111111111111;
    /// @dev A delegated quote key (another pair, also from the format check).
    uint256 private constant DELEG_PK = 0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba;

    address payable private constant LOCKER = payable(address(0xA11CE)); // the user in a buy
    address payable private constant USER = payable(address(0xB0B)); // the user in a sell
    address payable private constant STRANGER = payable(address(0x5EE));
    /// @dev The fee recipient. A separate address rather than an order side: otherwise the fee credit could not
    /// be told apart from the order payout and the check would become meaningless.
    address payable private constant FEE_TO = payable(address(0xFEE));
    uint16 private constant FEE_BPS = 30; // 0.30%

    uint256 private constant AMOUNT = 1 ether;
    /// @dev The XMR side of the deal, in atomic units (#110 step 3): the amount the level walk would have returned.
    uint256 private constant XMR_AMOUNT = 500_000_000_000; // 0.5 XMR
    /// @dev Surplus that arrived at the escrow BEYOND the usual paths: the rescue functions are checked against it.
    uint256 private constant EXTRA = 0.1 ether;
    /// @dev The amount of tokens on the escrow in the token checks (18 decimals, like a regular ERC-20).
    uint256 private constant TOKEN_AMOUNT = 1_000 ether;
    uint64 private constant READY_BY = 1_000_000;
    uint64 private constant T1 = 2_000_000;
    /// @dev The moment between READY_BY and T1: the CLAIM window. Here a claim is valid even WITHOUT the mark (issue #88).
    uint64 private constant MID = 1_500_000;
    /// @dev The quote's validity - IN SECONDS, on the SAME scale as the order deadlines and block.timestamp.
    /// The contract has one time unit; well past T1.
    uint64 private constant VALID_UNTIL = 2_000_000_000;

    /// @dev THE HALVES ARE SCALARS, and the commitment is now taken FROM THE POINT `half·G` (#123) rather than from a number.
    /// The values are small and well below the orders of both groups; they are what is presented in `claim`/`refund`.
    bytes32 private constant HALF_LOCKER = bytes32(uint256(0x0123456789abcdef));
    bytes32 private constant HALF_CLAIMER = bytes32(uint256(0xfedcba9876543210));
    /// @dev The secp256k1 group order. A revealed word at or above it is an alias of a smaller half and must be
    /// refused at the escrow, not left for every consumer to reduce.
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    /// @dev The commitments of these halves are `keccak256(x||y)` of their secp256k1 points `half·G`. Computed OUTSIDE
    /// Solidity (in the node the same points come from `publicHalves`): the test language has nothing to multiply a
    /// point by a scalar, and the contract can do it only via `ecrecover`. The binding is guarded by the test itself:
    /// the commitment must open by presenting the half and must NOT open by anything else.
    bytes32 private constant COMMIT_LOCKER = 0x51f8364c03d3f901c3e9416144057253ee4dcf5795cd0af380dc6b385e2c82e8;
    bytes32 private constant COMMIT_CLAIMER = 0xa96ba402ae8273e288246a9f6f18350bfffca8a7a803c4302a43f151961aca33;
    bytes32 private constant PT_LOCKER = keccak256("ed-point-locker");
    bytes32 private constant PT_CLAIMER = keccak256("ed-point-claimer");
    /// @dev The locker's VIEW point: without it the claimer cannot assemble the Monero address from the order fields.
    bytes32 private constant PT_VIEW_LOCKER = keccak256("ed-view-point-locker");

    address private registry;
    NinseiFeeVault private vault;
    /// @dev ONE COMMON FACTORY (issue #114): every order in these tests is a CLONE of its single implementation.
    NinseiEscrowFactory private factory;
    /// @dev Every order is a CREATE2 clone keyed by `quote.salt`, so two orders in one test must not share a salt.
    /// The builder stamps a fresh salt per quote; tests that predict an address set the salt themselves.
    uint256 private saltSeq;

    /// @dev The commitment-point for the KNOWN test halves. A separate function so that 40 existing call sites are
    /// not rewritten: their meaning ("the commitment corresponds to the derived half") is preserved, while the
    /// formula is now one for the whole project - `keccak256` of the secp256k1 point.
    function commitOf(bytes32 half) private pure returns (bytes32) {
        if (half == HALF_LOCKER) return COMMIT_LOCKER;
        if (half == HALF_CLAIMER) return COMMIT_CLAIMER;
        revert("no committed point for this half");
    }

    function providerAddr() private pure returns (address) {
        return vm.addr(PROVIDER_PK);
    }

    function delegAddr() private pure returns (address) {
        return vm.addr(DELEG_PK);
    }

    function setUp() public {
        // REGISTRY STAND-IN: a solo maker (provider == their own key) is registered. The escrow asks exactly this
        // registry, because the registry address is named in the ORDER CONDITIONS, not in a contract setting.
        registry = address(new TestRegistry());
        TestRegistry(registry).setProviderOf(providerAddr(), providerAddr());
        // THE ONE SHARED FACTORY: it deploys the single implementation and the single fee vault, and mints one
        // EIP-1167 clone per order. The quote must name the factory's own vault (#53 item 1).
        factory = new NinseiEscrowFactory();
        vault = NinseiFeeVault(factory.cashier());
    }

    // --- assembling the signed quote -------------------------------------------------------
    function mkQuote(
        address provider_,
        address quoteKey_,
        address locker_,
        address claimer_,
        uint256 amt,
        uint256 bps,
        address recipient_,
        uint64 validUntil_,
        uint256 nonce_
    ) private returns (OrderQuote.Quote memory q) {
        q.provider = provider_;
        q.quoteKey = quoteKey_;
        q.registry = registry;
        // THE FEE CASHIER IS PART OF THE SIGNED ORDER CONDITIONS (#103), not a factory setting.
        q.cashier = address(vault);
        q.locker = locker_;
        q.claimer = claimer_;
        q.amount = amt;
        q.readyBy = READY_BY;
        q.t1 = T1;
        q.salt = keccak256(abi.encodePacked("salt", nonce_, saltSeq++));
        q.commitHalfClaimer = commitOf(HALF_CLAIMER);
        q.edPointClaimer = PT_CLAIMER;
        q.chainId = block.chainid;
        q.feeBps = bps;
        q.fee = amt * bps / 10000; // the same formula as the contract: amount * bps / 10000, rounded down
        q.feeRecipient = recipient_;
        q.validUntil = validUntil_;
        q.nonce = nonce_;
        // THE XMR SIDE OF THE DEAL (#110 step 3): IN ATOMIC UNITS, bound into the SAME signed set as the asset amount.
        // In the tests the exact value is irrelevant - what matters is that it is inside the digest (see
        // testXmrAmountIsBoundIntoTheDigest).
        q.xmrAmount = XMR_AMOUNT;
        // THE DEPOSITOR'S FIELDS ARE PART OF THE SIGNED QUOTE. Tests that need another commitment set them before
        // signing (createWith does); the default is the funded-buy locker commitment.
        q.commitHalfLocker = commitOf(HALF_LOCKER);
        q.edPointLocker = PT_LOCKER;
        q.edViewPointLocker = PT_VIEW_LOCKER;
    }

    /// @dev A BUY: the provider takes the ETH (they are `claimer`), the user deposits (they are `locker`).
    function buyQuote(uint256 amt, uint256 bps, address recipient_) private returns (OrderQuote.Quote memory) {
        return mkQuote(providerAddr(), providerAddr(), LOCKER, providerAddr(), amt, bps, recipient_, VALID_UNTIL, 1);
    }

    /// @dev A SELL: the provider deposits the ETH (they are `locker`), the user takes it (they are `claimer`).
    function sellQuote(uint256 amt, uint256 bps, address recipient_) private returns (OrderQuote.Quote memory) {
        return mkQuote(providerAddr(), providerAddr(), providerAddr(), USER, amt, bps, recipient_, VALID_UNTIL, 2);
    }

    function signWith(OrderQuote.Quote memory q, uint256 pk) private view returns (bytes32 r, bytes32 s, uint8 v) {
        (v, r, s) = vm.sign(pk, OrderQuote.digest(q, address(this), block.chainid));
    }

    function sign(OrderQuote.Quote memory q) private view returns (bytes32 r, bytes32 s, uint8 v) {
        return signWith(q, PROVIDER_PK);
    }

    /// @dev A signature UNDER THE DOMAIN OF A SPECIFIC CONTRACT: on the escrow factory, verifyingContract = msg.sender,
    /// that is, the FACTORY's own address rather than the test's address. Therefore orders created by the factory are
    /// signed with its address.
    /// @dev A signature by ANY key under the domain of ANY verifying contract (the factory's address on the
    /// live path, the test's own address only where the contract is built without the factory - never now).
    function signWithFor(OrderQuote.Quote memory q, uint256 pk, address verifyingContract)
        private
        view
        returns (bytes32 r, bytes32 s, uint8 v)
    {
        (v, r, s) = vm.sign(pk, OrderQuote.digest(q, verifyingContract, block.chainid));
    }

    function signFor(OrderQuote.Quote memory q, address verifyingContract)
        private
        view
        returns (bytes32 r, bytes32 s, uint8 v)
    {
        return signWithFor(q, PROVIDER_PK, verifyingContract);
    }

    /// @dev ISSUE #114: AN ORDER IS A CLONE. Orders are created through the ONE factory, so `msg.sender` at the
    /// factory must be the quoted `locker` (the factory's own check). The helper impersonates the quote's locker
    /// and funds it, so a test need not carry the depositor's private key. The escrow at birth sets
    /// verifyingContract = the factory address, hence the signature is made under the FACTORY's domain.
    function createSigned(OrderQuote.Quote memory q, bytes32 r, bytes32 s, uint8 v, uint256 value)
        private
        returns (NinseiEscrow)
    {
        address l = q.locker;
        vm.deal(l, value);
        vm.prank(l);
        // The quote already names the depositor's fields; the old side arguments are gone.
        address escrow = factory.createOrderAndFund{value: value}(q, r, s, v);
        return NinseiEscrow(payable(escrow));
    }

    /// @dev The same, with the refusal caught: `try` needs the factory call directly inside it, so the wrapper
    /// is its own function rather than `try createSigned(...)`.
    function tryCreateSigned(OrderQuote.Quote memory q, bytes32 r, bytes32 s, uint8 v, uint256 value)
        private
        returns (bool succeeded)
    {
        address l = q.locker;
        vm.deal(l, value);
        vm.prank(l);
        try factory.createOrderAndFund{value: value}(q, r, s, v) returns (address) {
            succeeded = true;
        } catch {
            succeeded = false;
        }
    }

    function createWith(OrderQuote.Quote memory q, bytes32 cHL, uint256 value) private returns (NinseiEscrow) {
        q.commitHalfLocker = cHL;
        q.edPointLocker = PT_LOCKER;
        q.edViewPointLocker = PT_VIEW_LOCKER;
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        return createSigned(q, r, s, v, value);
    }

    function tryCreate(OrderQuote.Quote memory q, bytes32 cHL, uint256 value) private returns (bool succeeded) {
        q.commitHalfLocker = cHL;
        q.edPointLocker = PT_LOCKER;
        q.edViewPointLocker = PT_VIEW_LOCKER;
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        return tryCreateSigned(q, r, s, v, value);
    }

    /// @dev A funded BUY at a given rate: the test pays, the locker is LOCKER, the amount follows the rate.
    function fundedBuy(uint16 bps, address recipient_) private returns (NinseiEscrow) {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, bps, recipient_);
        uint256 need = AMOUNT + AMOUNT * bps / 10000;
        vm.deal(address(this), need);
        return createWith(q, commitOf(HALF_LOCKER), need);
    }

    /// @dev A funded SELL: the provider deposits EXACTLY the order amount (the fee will be withheld from the payout).
    function fundedSell(uint16 bps, address recipient_) private returns (NinseiEscrow) {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, bps, recipient_);
        vm.deal(address(this), AMOUNT);
        return createWith(q, commitOf(HALF_LOCKER), AMOUNT);
    }

    function fundedOrder() private returns (NinseiEscrow) {
        return fundedBuy(0, FEE_TO);
    }

    // =====================================================================================
    // 1) THE SIGNATURE VECTOR, COMPUTED BY ANOTHER LIBRARY (viem)
    // =====================================================================================

    /// @dev THE FIXED VECTOR COMPUTED BY ANOTHER LIBRARY (viem). Re-computed WHEN THE VALIDITY MOVED TO
    /// SECONDS (validUntil was 1758000000000 ms, became 1758000000 s): the field format itself did not change, but the
    /// digest value depends on the value - so the vector was updated rather than "supposed to stay the same". Here it
    /// checks the CONTRACT formula: the digest must match, and the signature must recover to the wallet address. The
    /// factory address and chainId are passed explicitly, because on the live path the constructor takes them
    /// (msg.sender and block.chainid), while the vector was computed for different ones.
    function testFixedVectorMatchesTheContractDigest() public pure {
        OrderQuote.Quote memory q = OrderQuote.Quote({
            provider: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            quoteKey: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            registry: 0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa,
            cashier: 0x7777777777777777777777777777777777777777,
            locker: 0x2222222222222222222222222222222222222222,
            claimer: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            amount: 1000000000000000,
            readyBy: 1758000000,
            t1: 1758003600,
            salt: 0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee,
            commitHalfClaimer: 0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb,
            edPointClaimer: 0xdddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd,
            chainId: 421614,
            feeBps: 30,
            fee: 3000000000000,
            feeRecipient: 0xCcCCccccCCCCcCCCCCCcCcCccCcCCCcCcccccccC,
            validUntil: 1758000000,
            nonce: 123456789,
            xmrAmount: 500000000000,
            claimTip: 0,
            commitHalfLocker: 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,
            edPointLocker: 0xcccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc,
            edViewPointLocker: 0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
        });
        address vectorFactory = 0x1111111111111111111111111111111111111111;
        // RECOMPUTED WHEN THE DEPOSITOR FIELDS JOINED THE SIGNED SET: the field set changed, so the digest and the
        // signature changed. The vector was recomputed rather than "supposed to stay the same".
        bytes32 want = 0x1ca0ecda8b9997b67821c1a03a5548428149b625f1bd753d01cbb138c3358ede;
        bytes32 got = OrderQuote.digest(q, vectorFactory, 421614);
        require(got == want, "the contract digest must match the viem-computed vector");

        // A signature from ANOTHER library (viem) must recover to the wallet address.
        bytes32 r = 0x45df6a52e154021f9e91b33cf93c19c85f66039656eb2fb5643b417b14ef5434;
        bytes32 s = 0x344fff6b76ec238b8ffce095224c6d0c19b33f18a69edce28d4831a77a6a52ec;
        uint8 v = 27;
        require(
            OrderQuote.recover(q, vectorFactory, 421614, r, s, v) == 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            "the vector signature must recover to the wallet address"
        );
    }

    /// @dev THE LOCKER'S THREE FIELDS ARE PART OF THE SIGNED QUOTE. They used to travel beside it, so one
    /// signature could authorize a decoy escrow. A changed field must change the digest, and the signature made
    /// for the original quote must not recover for the changed one.
    function testLockerFieldsArePartOfTheSignedQuote() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.commitHalfLocker = commitOf(HALF_LOCKER);
        q.edPointLocker = PT_LOCKER;
        q.edViewPointLocker = PT_VIEW_LOCKER;
        OrderQuote.Quote memory decoy = buyQuote(AMOUNT, 0, FEE_TO);
        decoy.salt = q.salt; // isolate the locker field from the quote builder's fresh salt
        decoy.commitHalfLocker = q.commitHalfLocker;
        decoy.edPointLocker = keccak256("decoy locker point");
        decoy.edViewPointLocker = q.edViewPointLocker;

        bytes32 original = OrderQuote.digest(q, address(factory), block.chainid);
        bytes32 changed = OrderQuote.digest(decoy, address(factory), block.chainid);
        require(original != changed, "changing a locker field must change the signed digest");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        require(
            OrderQuote.recover(q, address(factory), block.chainid, r, s, v) == providerAddr(),
            "the original locker fields must recover to the provider"
        );
        require(
            OrderQuote.recover(decoy, address(factory), block.chainid, r, s, v) != providerAddr(),
            "the same signature must not authorize different locker fields"
        );

        // THE ADDRESS IS THE CONDITIONS. The same quote with a different depositor point must predict a different
        // escrow, otherwise the signature would bind the digest but not the clone that receives the money.
        NinseiEscrowFactory addressFactory = new NinseiEscrowFactory();
        require(
            addressFactory.predict(q, r, s, v) != addressFactory.predict(decoy, r, s, v),
            "different locker fields must give different escrow addresses"
        );

        NinseiEscrow escrow = createWith(q, q.commitHalfLocker, AMOUNT);
        require(escrow.commitHalfLocker() == q.commitHalfLocker, "the quote's half commitment must be stored");
        require(escrow.edPointLocker() == q.edPointLocker, "the quote's locker point must be stored");
        require(escrow.edViewPointLocker() == q.edViewPointLocker, "the quote's view point must be stored");
    }

    /// @dev THE XMR AMOUNT IS PART OF THE SIGNED SET (#110 step 3). One atomic unit apart must give a different digest,
    /// and a signature made over one `xmrAmount` must NOT recover to the provider for another. If the field were dropped
    /// from ORDER_QUOTE_TYPEHASH / structHash while kept in the struct, the two digests would coincide again and this
    /// require would fail - that is the breaking run for "xmrAmount actually joined the signature".
    function testXmrAmountIsBoundIntoTheDigest() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        OrderQuote.Quote memory other = buyQuote(AMOUNT, 0, FEE_TO);
        other.salt = q.salt; // isolate xmrAmount from the quote builder's fresh salt
        other.xmrAmount = q.xmrAmount + 1; // one atomic unit apart
        bytes32 d1 = OrderQuote.digest(q, address(this), block.chainid);
        bytes32 d2 = OrderQuote.digest(other, address(this), block.chainid);
        require(d1 != d2, "xmrAmount is inside the signed set: a change must change the digest");

        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        require(
            OrderQuote.recover(q, address(this), block.chainid, r, s, v) == providerAddr(),
            "the quote must recover to the provider"
        );
        require(
            OrderQuote.recover(other, address(this), block.chainid, r, s, v) != providerAddr(),
            "a signature over one xmrAmount must not verify for another"
        );
    }

    // =====================================================================================
    // 2) QUOTE VERIFICATION AT ORDER BIRTH
    // =====================================================================================

    function testValidQuoteIsAccepted() public {
        NinseiEscrow escrow = fundedOrder();
        require(escrow.provider() == providerAddr(), "the provider must be stored");
        require(escrow.quoteKey() == providerAddr(), "the signing key must be stored");
        require(escrow.registry() == registry, "the registry must be stored as an order term");
        require(escrow.feeOnTop(), "the provider claims, so the fee is paid on top (a buy)");
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the exact amount must fund the order");
    }

    /// @dev Removing the signature/key check reddens exactly this: the quote is signed by a key OTHER than the named one.
    function testSignatureByAnotherKeyIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signWithFor(q, DELEG_PK, address(factory)); // signed by a key other than quoteKey
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreateSigned(q, r, s, v, AMOUNT);
        require(fails, "a quote signed by another key must be rejected");
    }

    /// @dev SUBSTITUTING A FIELD AFTER SIGNING must break recovery: the field is inside the signature, not next to it.
    function testTamperedQuoteIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        q.amount = AMOUNT + 1; // the field changed after signing
        vm.deal(address(this), AMOUNT + 1);
        bool fails;
        fails = !tryCreateSigned(q, r, s, v, AMOUNT + 1);
        require(fails, "a tampered quote must not verify");
    }

    /// @dev A HIGH `s` (EIP-2) is rejected: otherwise one signature would travel in two shapes, and the order
    /// address depends on its bytes.
    function testHighSSignatureIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes32 sHigh = bytes32(n - uint256(s));
        uint8 vFlip = v == 27 ? 28 : 27;
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreateSigned(q, r, sHigh, vFlip, AMOUNT);
        require(fails, "a high-s signature must be rejected");
    }

    /// @dev THE REGISTRY - FROM THE ORDER CONDITIONS: it decides whose key this is. Removing the registry check
    /// (accept any key) reddens this test: an unknown key would pass.
    function testUnknownQuoteKeyIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.quoteKey = delegAddr(); // the key is not registered
        (bytes32 r, bytes32 s, uint8 v) = signWithFor(q, DELEG_PK, address(factory));
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreateSigned(q, r, s, v, AMOUNT);
        require(fails, "a quote key unknown to the registry must be rejected");
    }

    /// @dev THE REGISTRY ANSWERS A DIFFERENT PROVIDER - also a refusal: a signature must not vouch for itself.
    function testWrongProviderForTheKeyIsRejected() public {
        TestRegistry(registry).setProviderOf(providerAddr(), STRANGER); // the key belongs to ANOTHER
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a key that maps to another provider must be rejected");
    }

    /// @dev THE PROVIDER IS NEITHER THE DEPOSITOR NOR THE CLAIMER: it is unknown from which side to take the fee.
    function testProviderOutsideTheOrderIsRejected() public {
        OrderQuote.Quote memory q =
            mkQuote(providerAddr(), providerAddr(), LOCKER, USER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 3);
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "an order whose provider is neither side must be rejected");
    }

    /// @dev AN EXPIRED VALIDITY is rejected even if the signature is valid.
    function testExpiredQuoteIsRejected() public {
        // WE PIN TIME: in Foundry block.timestamp = 1 by default, and "a second earlier" would coincide with
        // zero - that is, degenerate into another branch (validUntil == 0). An explicit reference point keeps both
        // halves of the check meaningful.
        vm.warp(1_000_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.readyBy = uint64(block.timestamp + 1_000);
        q.t1 = q.readyBy + 1_000;
        q.validUntil = uint64(block.timestamp) - 1; // one second earlier: one scale - seconds
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "an expired quote must be rejected");

        // Control from both sides: a validity exactly on the boundary is accepted.
        OrderQuote.Quote memory ok = buyQuote(AMOUNT, 0, FEE_TO);
        ok.readyBy = uint64(block.timestamp + 1_000);
        ok.t1 = ok.readyBy + 1_000;
        ok.validUntil = uint64(block.timestamp);
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(ok, commitOf(HALF_LOCKER), AMOUNT);
        require(escrow.validUntil() == uint64(block.timestamp), "on the boundary the quote must be accepted");
    }

    /// @dev A QUOTE FOR ANOTHER NETWORK is rejected: chainId is bound in the domain and in the body.
    function testQuoteForAnotherChainIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.chainId = block.chainid + 1;
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreateSigned(q, r, s, v, AMOUNT);
        require(fails, "a quote signed for another chain must be rejected");
    }

    /// @dev THERE IS NO REGISTRY AT THE ADDRESS (no code): there is no `providerOf` answer, and an order cannot be built on it.
    function testRegistryWithoutCodeIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.registry = STRANGER; // an address without code
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreateSigned(q, r, s, v, AMOUNT);
        require(fails, "a registry address with no code must be rejected");
    }

    /// @dev A DELEGATED KEY REALLY WORKS: the provider registers in a REAL registry, adds a key with a wallet
    /// signature, and a quote signed by THAT key is accepted.
    function testDelegatedKeyEndToEndWithTheRealRegistry() public {
        NinseiMakerRegistry real = new NinseiMakerRegistry();
        vm.prank(providerAddr());
        real.set("http://maker.example", bytes32(0), 6, address(0xFAB1));
        // The DELEGATED KEY signs the consent; the wallet is still the caller that records it.
        bytes32 proofDigest = real.quoteKeyDigest(providerAddr(), delegAddr(), real.nonce(providerAddr()));
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(DELEG_PK, proofDigest);
        vm.prank(providerAddr());
        real.addQuoteKey(delegAddr(), abi.encodePacked(pr, ps, pv));

        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.registry = address(real);
        q.provider = providerAddr();
        q.quoteKey = delegAddr(); // the quote is signed by a DELEGATED key
        (bytes32 r, bytes32 s, uint8 v) = signWithFor(q, DELEG_PK, address(factory));
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createSigned(q, r, s, v, AMOUNT);
        require(
            escrow.quoteKey() == delegAddr() && escrow.provider() == providerAddr(),
            "a delegated key must be accepted for the wallet that registered it"
        );
    }

    // =====================================================================================
    // 3) ORDER CONDITIONS
    // =====================================================================================

    /// @dev Every case starts from a VALID depositor commitment and a valid point, then breaks exactly one
    /// field. The old helper passed `bytes32(0)` as the locker commitment, so every case reverted there and the
    /// seven named refusals below were never reached (#53 item 7).
    function expectRevertOnCreate(
        bytes32 commitB,
        bytes32 ptB,
        bytes32 viewPt,
        uint256 amt,
        uint64 readyBy,
        uint64 t1,
        bytes4 expected
    ) private {
        OrderQuote.Quote memory q = buyQuote(amt, 0, FEE_TO);
        q.commitHalfClaimer = commitB;
        q.edPointClaimer = ptB;
        q.edViewPointLocker = viewPt;
        q.commitHalfLocker = commitOf(HALF_LOCKER);
        q.readyBy = readyBy;
        q.t1 = t1;
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(q.locker, amt + 1);
        vm.prank(q.locker);
        vm.expectRevert(expected);
        factory.createOrderAndFund{value: amt == 0 ? 1 : amt}(q, r, s, v);
    }

    function testBadTermsRejected() public {
        bytes32 cB = commitOf(HALF_CLAIMER);
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, 0, READY_BY, T1, NinseiEscrow.BadTerms.selector);
        expectRevertOnCreate(
            bytes32(0), PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, NinseiEscrow.BadTerms.selector
        );
        expectRevertOnCreate(cB, bytes32(0), PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, NinseiEscrow.BadTerms.selector);
        expectRevertOnCreate(cB, PT_CLAIMER, bytes32(0), AMOUNT, READY_BY, T1, NinseiEscrow.BadTerms.selector);
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, 0, T1, NinseiEscrow.BadTerms.selector);
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, T1, T1, NinseiEscrow.BadTerms.selector);
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, T1, READY_BY, NinseiEscrow.BadTerms.selector);

        // Control: correct conditions must be accepted, otherwise the checks above mean nothing.
        NinseiEscrow ok = fundedOrder();
        require(address(ok) != address(0), "valid terms must be accepted");
    }

    function testLockerAndClaimerMustDiffer() public {
        OrderQuote.Quote memory q =
            mkQuote(providerAddr(), providerAddr(), LOCKER, LOCKER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 4);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(LOCKER, AMOUNT);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrow.BadTerms.selector);
        factory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
    }

    /// @dev THE DEPOSIT IS MEASURED WHERE IT NOW LIVES - AT ORDER BIRTH. The amount depends on the
    /// direction: a buy requires `amount + fee` (the user-locker pays the fee on top).
    function testCreationRequiresExactAmount() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT - 1);
        require(fails, "a wrong amount must be rejected at creation");

        fails = !tryCreate(q, commitOf(HALF_LOCKER), 0);
        require(fails, "an unfunded order must not be creatable at all");

        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the exact amount must be accepted once, at creation");
    }

    // --- windows and halves (issue #88 - NOT TO BE TOUCHED) -------------------------------

    function testMarkReadyOnlyLockerAndOnlyBeforeReadyBy() public {
        NinseiEscrow escrow = fundedOrder();
        bool fails;
        vm.prank(STRANGER);
        try escrow.markReady() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "only the locker marks ready");

        vm.warp(READY_BY);
        vm.prank(LOCKER);
        try escrow.markReady() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "ready window must be closed at readyBy");

        vm.warp(READY_BY - 1);
        vm.prank(LOCKER);
        escrow.markReady();
        require(escrow.ready(), "ready must be set");
    }

    /// @dev A CLAIMER IS NOT A LOCKER on a buy: the provider is the claimer. Letting the claimer mark ready would
    /// close the ready gate before `readyBy` and let the claimer take the deposit at once. The exact selector keeps
    /// the refusal tied to `NotLocker`, not to an earlier check.
    function testMarkReadyRejectsBuyClaimer() public {
        NinseiEscrow buy = fundedOrder();
        vm.prank(providerAddr());
        vm.expectRevert(NinseiEscrow.NotLocker.selector);
        buy.markReady();
        require(!buy.ready(), "the buy claimer must not mark ready");
    }

    /// @dev A CLAIMER IS NOT A LOCKER on a sale: the user is the claimer. Same rule, the other direction.
    function testMarkReadyRejectsSaleClaimer() public {
        NinseiEscrow sale = fundedSell(0, FEE_TO);
        vm.prank(USER);
        vm.expectRevert(NinseiEscrow.NotLocker.selector);
        sale.markReady();
        require(!sale.ready(), "the sale claimer must not mark ready");
    }

    function testClaimWithoutReadyAfterReadyBy() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(MID);
        require(!escrow.ready(), "the stand must carry no mark");
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "after readyBy the claimer takes the ETH without a mark");
        require(escrow.claimed(), "status must show claimed");
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claimer half must be published");
        require(escrow.revealedByClaimer(), "revealed by claimer, not by refund");
        require(address(escrow).balance == 0, "escrow must be empty after the claim");
    }

    function testClaimWithoutReadyBeforeReadyByReverts() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(READY_BY - 1);
        bool fails;
        try escrow.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "before readyBy the claim still requires the mark");
        require(address(escrow).balance == AMOUNT, "funds must stay in escrow before readyBy");
        require(!escrow.claimed(), "the failed claim must not change the state");
    }

    function testClaimPaysClaimerAndRevealsHalf() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "claim must pay the claimer");
        require(address(escrow).balance == 0, "escrow must be empty after claim");
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claimer half must be revealed");
        require(escrow.revealedByClaimer(), "revealed by claimer");
    }

    /// @dev THE TIP IS PAID OUT OF THE PAYOUT, IN THE SAME CLAIM (#18). A sender that is not the claimer takes the
    /// tip; the claimer receives the rest. Nothing is handed out before the claim succeeds, so the gift cannot be farmed.
    function testClaimTipGoesToSenderAndClaimerKeepsTheRest() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, 0, FEE_TO);
        q.claimTip = 0.01 ether;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        uint256 senderBefore = STRANGER.balance;
        uint256 claimerBefore = USER.balance;
        vm.prank(STRANGER);
        escrow.claim(HALF_CLAIMER);
        require(STRANGER.balance == senderBefore + q.claimTip, "the sender must receive the tip");
        require(USER.balance == claimerBefore + AMOUNT - q.claimTip, "the claimer must receive the payout less the tip");
        require(address(escrow).balance == 0, "escrow must be empty after claim");
    }

    /// @dev A CLAIMER THAT SENDS THE CLAIM KEEPS THE WHOLE PAYOUT: the tip is for a third-party sender only.
    function testClaimTipIsNotTakenFromTheClaimer() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, 0, FEE_TO);
        q.claimTip = 0.01 ether;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        uint256 before = USER.balance;
        vm.prank(USER);
        escrow.claim(HALF_CLAIMER);
        require(USER.balance == before + AMOUNT, "a claimer that sends the claim keeps the whole payout");
    }

    /// @dev A TIP ABOVE THE PAYOUT IS REFUSED AT BIRTH, not at claim time when the seller can no longer choose.
    function testClaimTipAboveThePayoutIsRefused() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, 0, FEE_TO);
        q.claimTip = AMOUNT + 1;
        vm.deal(address(this), AMOUNT);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a tip above the payout must be rejected");
    }

    /// @dev THE TIP IS INSIDE THE SIGNED SET: one wei apart gives another digest.
    function testClaimTipIsBoundIntoTheDigest() public {
        OrderQuote.Quote memory q1 = sellQuote(AMOUNT, 0, FEE_TO);
        // A memory struct assignment is a reference, so the second quote is built fresh and then given the same salt.
        OrderQuote.Quote memory q2 = sellQuote(AMOUNT, 0, FEE_TO);
        q2.salt = q1.salt;
        q2.claimTip = q1.claimTip + 1;
        bytes32 d1 = OrderQuote.digest(q1, address(this), block.chainid);
        bytes32 d2 = OrderQuote.digest(q2, address(this), block.chainid);
        require(d1 != d2, "claimTip is inside the signed set: a change must change the digest");
    }

    /// @dev THE TIP BOUND IS THE PAYOUT ITSELF, WITH THE FEE TAKEN OUT ON A SELL. No share cap is imposed: the
    /// tip follows the claim gas price, not the sale size. The payout amount is accepted and one wei above it is
    /// refused at birth.
    function testClaimTipBoundaryUsesTheFeeAdjustedPayout() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        uint256 payout = AMOUNT - fee;
        q.claimTip = payout;
        vm.deal(address(this), AMOUNT);
        require(tryCreate(q, commitOf(HALF_LOCKER), AMOUNT), "a tip equal to the payout must be accepted");

        OrderQuote.Quote memory tooHigh = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        tooHigh.claimTip = payout + 1;
        vm.deal(address(this), AMOUNT);
        require(!tryCreate(tooHigh, commitOf(HALF_LOCKER), AMOUNT), "a tip above the payout must be refused");
    }

    /// @dev THE SUM WITH A FEE. A tip is taken from the payout, not from the gross amount: the claimer receives
    /// `amount - fee - tip`, the fee goes to the vault, and the sender takes exactly the tip.
    function testClaimTipSplitWithAFeeIsExact() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        q.claimTip = 0.01 ether;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        uint256 senderBefore = STRANGER.balance;
        uint256 claimerBefore = USER.balance;
        uint256 vaultBefore = vault.balanceOf(FEE_TO);
        vm.prank(STRANGER);
        escrow.claim(HALF_CLAIMER);
        require(STRANGER.balance == senderBefore + q.claimTip, "the sender must take exactly the tip");
        require(
            USER.balance == claimerBefore + AMOUNT - fee - q.claimTip, "the claimer must take the payout less the tip"
        );
        require(vault.balanceOf(FEE_TO) == vaultBefore + fee, "the fee must still be credited in full");
        require(address(escrow).balance == 0, "the escrow must be empty after the split");
    }

    /// @dev A TIP SENDER THAT REFUSES ETH CANNOT TAKE THE CLAIM HALF-WAY. The tip is paid before the claimer's
    /// payout; a failed tip call reverts the whole claim, so the half is not published and the order stays open.
    function testRefusingTipSenderStopsTheClaim() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.claimTip = 0.01 ether;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        RefusingTipSender sender = new RefusingTipSender();
        bool fails;
        try sender.claim(escrow, HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a refusing tip sender must make the claim revert");
        require(!escrow.claimed(), "the failed claim must not close the order");
        require(escrow.revealedHalf() == bytes32(0), "the failed claim must not reveal the half");
        require(address(escrow).balance == AMOUNT, "the deposit must stay in the escrow");
    }

    /// @dev A TIP SENDER THAT RE-ENTERS FROM THE TIP CALLBACK CANNOT CLAIM TWICE. `claimed` is set before the tip
    /// transfer; the inner claim is refused, while the outer claim pays the claimer and takes one tip.
    function testReentrantTipSenderCannotClaimTwice() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        q.claimTip = 0.01 ether;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        ReentrantTipSender sender = new ReentrantTipSender();
        uint256 claimerBefore = USER.balance;
        sender.claim(escrow, HALF_CLAIMER);
        require(sender.innerReverted(), "the inner claim must hit AlreadyClosed");
        require(escrow.claimed(), "the outer claim must close the order");
        require(USER.balance == claimerBefore + AMOUNT - fee - q.claimTip, "the claimer must be paid once");
        require(address(sender).balance == q.claimTip, "the sender must take exactly one tip");
    }

    /// @dev THE TIP IS INSIDE `termsHash`, NOT ONLY THE EIP-712 DIGEST. The hash is compared against a mirror of the
    /// formula: an implementation that hashes a zero tip instead of `_claimTip()` stops matching this equality.
    function testClaimTipIsBoundIntoTermsHash() public {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.claimTip = 12345;
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        bytes32 expected = keccak256(
            abi.encode(
                providerAddr(),
                USER,
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(FEE_BPS),
                fee,
                FEE_TO,
                q.claimTip,
                q.xmrAmount
            )
        );
        require(escrow.termsHash() == expected, "claimTip must be the last field of the on-chain terms hash");
    }

    /// @dev Fuzz inputs are mapped into a range instead of using `vm.bound`: the cheatcode is not part of the minimal
    /// Vm surface this file declares, and a local modulo keeps the tests independent of cheatcode changes.
    function clamp(uint256 x, uint256 lo, uint256 hi) private pure returns (uint256) {
        require(hi >= lo, "empty range");
        uint256 span = hi - lo + 1;
        if (span == 0) return lo;
        return lo + (x % span);
    }

    /// @dev FUZZ: the fee the escrow stores is always the signed rate applied by the contract's own formula, and the
    /// direction stays "fee on top" for a buy. A division or rounding drift would show here at some amount.
    function testFuzzFeeFollowsTheContractFormula(uint256 amount, uint16 bps) public {
        amount = clamp(amount, 1, 1e30);
        bps = uint16(clamp(uint256(bps), 0, 200));
        OrderQuote.Quote memory q = buyQuote(amount, bps, FEE_TO);
        uint256 fee = amount * bps / 10000;
        vm.deal(address(this), amount + fee);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), amount + fee);
        require(escrow.fee() == fee, "the stored fee must be amount * bps / 10000");
        require(escrow.feeBps() == bps, "the stored rate must be the signed one");
        require(escrow.feeOnTop(), "a buy pays the fee on top");
    }

    /// @dev FUZZ: for every tip the escrow accepts, the sender takes exactly the tip and the claimer exactly the rest.
    /// The sum is the payout at both ends, so no wei is created or lost by the split.
    function testFuzzClaimTipSplitIsExact(uint256 amount, uint256 tip) public {
        amount = clamp(amount, 1, 1e24);
        tip = clamp(tip, 0, amount);
        OrderQuote.Quote memory q = sellQuote(amount, 0, FEE_TO);
        q.claimTip = tip;
        vm.deal(address(this), amount);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), amount);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        uint256 senderBefore = STRANGER.balance;
        uint256 claimerBefore = USER.balance;
        vm.prank(STRANGER);
        escrow.claim(HALF_CLAIMER);
        require(STRANGER.balance == senderBefore + tip, "the sender must take exactly the tip");
        require(USER.balance == claimerBefore + amount - tip, "the claimer must take the payout less the tip");
        require(address(escrow).balance == 0, "the escrow must be empty");
    }

    /// @dev FUZZ: a tip above the payout is refused at birth for every such pair, not only for the fixed vector.
    function testFuzzClaimTipAbovePayoutIsRefused(uint256 amount, uint256 tip) public {
        amount = clamp(amount, 1, 1e24);
        tip = clamp(tip, amount + 1, amount + 1e24);
        OrderQuote.Quote memory q = sellQuote(amount, 0, FEE_TO);
        q.claimTip = tip;
        vm.deal(address(this), amount);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), amount);
        require(fails, "a tip above the payout must be rejected at birth");
    }

    /// @dev FUZZ: the tip split stays exact when the order carries a fee. The fee is deducted before the tip bound,
    /// so a fee-bearing order must not let the sender take the fee or the claimer lose more than the tip.
    function testFuzzClaimTipSplitWithFeeIsExact(uint256 amount, uint16 bps, uint256 tip) public {
        amount = clamp(amount, 1, 1e24);
        bps = uint16(clamp(uint256(bps), 0, 200));
        uint256 fee = amount * bps / 10000;
        tip = clamp(tip, 0, amount - fee);
        OrderQuote.Quote memory q = sellQuote(amount, bps, FEE_TO);
        q.claimTip = tip;
        vm.deal(address(this), amount);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), amount);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        uint256 senderBefore = STRANGER.balance;
        uint256 claimerBefore = USER.balance;
        uint256 vaultBefore = vault.balanceOf(FEE_TO);
        vm.prank(STRANGER);
        escrow.claim(HALF_CLAIMER);
        require(STRANGER.balance == senderBefore + tip, "the sender must take exactly the tip");
        require(USER.balance == claimerBefore + amount - fee - tip, "the claimer must take the payout less the tip");
        require(vault.balanceOf(FEE_TO) == vaultBefore + fee, "the fee must be credited in full");
        require(address(escrow).balance == 0, "the escrow must be empty");
    }

    function testClaimRejectsWrongHalf() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        bool fails;
        try escrow.claim(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "half of the other side must be rejected");
        try escrow.claim(bytes32(0)) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "zero half must be rejected");
    }

    function testClaimAfterT1Reverts() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(T1);
        bool fails;
        try escrow.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "claim after t1 must be rejected");
        require(address(escrow).balance == AMOUNT, "funds must stay in escrow");
    }

    function testClaimBoundaryIsExactlyT1() public {
        NinseiEscrow lastMoment = fundedOrder();
        NinseiEscrow atT1 = fundedOrder();
        vm.prank(LOCKER);
        lastMoment.markReady();
        vm.prank(LOCKER);
        atT1.markReady();

        vm.warp(T1 - 1);
        lastMoment.claim(HALF_CLAIMER);
        require(lastMoment.claimed(), "claim one second before t1 must succeed");

        vm.warp(T1);
        bool fails;
        try atT1.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "claim exactly at t1 must be rejected");
        require(address(atT1).balance == AMOUNT, "funds must stay in escrow at t1");
    }

    /// @dev AN UNMARKED CLAIM OPENS AT `readyBy` ITSELF: one second before it the claim is NotReady, at it the claimer
    /// is paid.
    function testUnmarkedClaimOpensExactlyAtReadyBy() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(READY_BY - 1);
        vm.expectRevert(NinseiEscrow.NotReady.selector);
        escrow.claim(HALF_CLAIMER);
        vm.warp(READY_BY);
        escrow.claim(HALF_CLAIMER);
        require(escrow.claimed(), "an unmarked claim at readyBy must succeed");
        require(providerAddr().balance == AMOUNT, "an unmarked claim at readyBy must pay the claimer");
    }

    /// @dev THE UNMARKED EARLY REFUND CLOSES AT `readyBy` ITSELF: one second before it the locker is repaid, at it and
    /// after it the refund is TooEarly (the late refund opens only at `t1`).
    function testUnmarkedRefundClosesExactlyAtReadyBy() public {
        NinseiEscrow early = fundedOrder();
        NinseiEscrow atReadyBy = fundedOrder();
        vm.warp(READY_BY - 1);
        early.refund(HALF_LOCKER);
        require(early.refunded(), "an unmarked refund before readyBy must succeed");
        require(LOCKER.balance == AMOUNT, "an unmarked refund before readyBy must repay the locker");
        vm.warp(READY_BY);
        vm.expectRevert(NinseiEscrow.TooEarly.selector);
        atReadyBy.refund(HALF_LOCKER);
        vm.warp(READY_BY + 1);
        vm.expectRevert(NinseiEscrow.TooEarly.selector);
        atReadyBy.refund(HALF_LOCKER);
        require(address(atReadyBy).balance == AMOUNT, "the deposit must stay in the escrow");
    }

    function testRefundWindowsDoNotOverlapClaim() public {
        bool fails;
        // 1) BEFORE readyBy, NO MARK: the refund is OPEN.
        NinseiEscrow unmarked = fundedOrder();
        vm.warp(READY_BY - 1);
        require(!unmarked.ready(), "the stand must carry no mark");
        vm.prank(STRANGER);
        unmarked.refund(HALF_LOCKER);
        require(unmarked.refunded(), "before readyBy, without a mark, the refund is open");
        require(unmarked.revealedHalf() == HALF_LOCKER, "the refund must publish the depositor half");
        require(!unmarked.revealedByClaimer(), "revealed by refund, not by claim");
        require(LOCKER.balance == AMOUNT, "the depositor must get the ETH back");
        try unmarked.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a refunded order cannot be claimed");

        // 2) BEFORE readyBy, MARK SET: no refund for ANYONE.
        NinseiEscrow marked = fundedOrder();
        vm.prank(LOCKER);
        marked.markReady();
        vm.warp(READY_BY - 1);
        vm.prank(LOCKER);
        try marked.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "with the mark set, even the locker cannot refund before readyBy");
        vm.prank(STRANGER);
        try marked.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "with the mark set, a stranger cannot refund before readyBy");
        require(address(marked).balance == AMOUNT, "funds must stay while the claim window runs");

        // 3) [readyBy, t1), NO MARK: no refund - here the second side takes it.
        NinseiEscrow sla = fundedOrder();
        vm.warp(READY_BY + 1);
        require(!sla.ready(), "the stand must carry no mark");
        vm.prank(STRANGER);
        try sla.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "in [readyBy, t1) there is no refund window even without a mark");
        require(address(sla).balance == AMOUNT, "funds must stay for the claimer");
        uint256 before = providerAddr().balance;
        sla.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "in [readyBy, t1) the claimer takes the ETH");
    }

    function testWindowsNeverOverlap() public {
        bool fails = false;
        // ALL ORDERS ARE BORN BEFORE THE CLOCK MOVES: a new guard refuses creation after `readyBy`.
        NinseiEscrow a = fundedOrder();
        NinseiEscrow b = fundedOrder();
        NinseiEscrow e = fundedOrder();
        NinseiEscrow c = fundedOrder();
        NinseiEscrow d = fundedOrder();
        vm.prank(LOCKER);
        b.markReady();
        vm.prank(LOCKER);
        e.markReady();

        // without a mark, BEFORE readyBy: claim NO, refund YES
        vm.warp(READY_BY - 1);
        try a.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "no mark, before readyBy: claim must be closed");
        vm.prank(STRANGER);
        a.refund(HALF_LOCKER);
        require(a.refunded(), "no mark, before readyBy: refund must be open");

        // with a mark, BEFORE readyBy: claim YES, refund NO
        vm.warp(READY_BY - 1);
        vm.prank(STRANGER);
        try b.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "marked, before readyBy: refund must be closed");
        b.claim(HALF_CLAIMER);
        require(b.claimed(), "marked, before readyBy: claim must be open");

        // without a mark, IN [readyBy, t1): claim YES, refund NO
        vm.warp(MID);
        vm.prank(STRANGER);
        try c.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "[readyBy, t1) without a mark: refund must be closed");
        c.claim(HALF_CLAIMER);
        require(c.claimed(), "[readyBy, t1) without a mark: claim must be open");

        // without a mark, AFTER t1: claim NO, refund YES
        vm.warp(T1);
        try d.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "after t1: claim must be closed");
        vm.prank(STRANGER);
        d.refund(HALF_LOCKER);
        require(d.refunded(), "after t1: refund must be open");

        // with a mark, AFTER t1: claim NO, refund YES
        vm.warp(T1);
        try e.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "after t1 with a mark: claim must be closed");
        vm.prank(STRANGER);
        e.refund(HALF_LOCKER);
        require(e.refunded(), "after t1 with a mark: refund must be open");
    }

    function testAnybodyCanRefundAfterT1AndLockerGetsPaid() public {
        NinseiEscrow escrow = fundedOrder();
        uint256 lockerBefore = LOCKER.balance;
        uint256 callerBefore = STRANGER.balance;
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == lockerBefore + AMOUNT, "refund must go to the locker");
        require(STRANGER.balance == callerBefore, "caller must not receive anything");
        require(escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(), "the locker half must be revealed");
    }

    function testRefundRejectsWrongHalf() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        bool fails;
        try escrow.refund(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "half of the other side must be rejected");
    }

    function testClaimRejectsHalfPlusTheCurveOrder() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        bytes32 alias_ = bytes32(SECP_N + uint256(HALF_CLAIMER));
        vm.expectRevert(NinseiEscrow.BadHalf.selector);
        escrow.claim(alias_);
        require(address(escrow).balance == AMOUNT, "an alias claim must not move funds");
        require(!escrow.claimed(), "an alias claim must not change the state");
    }

    function testRefundRejectsHalfPlusTheCurveOrder() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        bytes32 alias_ = bytes32(SECP_N + uint256(HALF_LOCKER));
        vm.expectRevert(NinseiEscrow.BadHalf.selector);
        escrow.refund(alias_);
        require(address(escrow).balance == AMOUNT, "an alias refund must not move funds");
        require(!escrow.refunded(), "an alias refund must not change the state");
    }

    // --- the claimer's decline (issue #8): the counterpart of a refusal ----------------------

    /// @dev When the maker REFUSES a funded order, the claimer closes it and the WHOLE balance returns to the
    /// locker, exactly as the locker's own refund would - the fee included, and with NO half revealed.
    function testDeclineRefundsTheLockerTheWholeBalance() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        uint256 lockerBefore = LOCKER.balance;
        vm.prank(providerAddr()); // in a buy the claimer is the provider
        vm.expectEmit(true, false, false, false);
        emit Declined(providerAddr());
        escrow.decline();
        require(escrow.refunded(), "a decline must set refunded");
        require(!escrow.claimed(), "a decline must not mark the order claimed");
        require(
            LOCKER.balance == lockerBefore + AMOUNT + fee,
            "the whole balance, the fee included, must return to the locker"
        );
        require(address(escrow).balance == 0, "the escrow must be empty after a decline");
        require(vault.balanceOf(FEE_TO) == 0, "a decline takes no fee");
        require(escrow.revealedHalf() == bytes32(0), "a decline must reveal no half");
        require(!escrow.revealedByClaimer(), "a decline is not a reveal");
    }

    /// @dev THE OTHER DIRECTION: the provider-locker funds and the user-claimer declines; the provider gets the
    /// whole balance back and the provider's half is NOT published.
    function testDeclineRefundsTheLockerInTheSellDirection() public {
        NinseiEscrow escrow = fundedSell(0, FEE_TO);
        require(escrow.claimer() == USER, "the user must be the claimer");
        uint256 before = providerAddr().balance;
        vm.prank(USER);
        escrow.decline();
        require(providerAddr().balance == before + AMOUNT, "the provider-locker must get the whole balance back");
        require(escrow.revealedHalf() == bytes32(0), "a decline must reveal no half");
    }

    /// @dev DECLINE IS THE CLAIMER'S ALONE: neither the locker nor a stranger may close the order this way.
    function testDeclineOnlyClaimer() public {
        NinseiEscrow escrow = fundedOrder();
        bool fails;
        vm.prank(LOCKER);
        try escrow.decline() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "the locker must not decline");
        vm.prank(STRANGER);
        try escrow.decline() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a stranger must not decline");
        require(!escrow.refunded(), "a refused decline must not change the state");
        require(address(escrow).balance == AMOUNT, "the funds must stay in the escrow");
    }

    /// @dev THE SAFETY RULE OF THE DECLINE: once `ready` is set the locker has confirmed the XMR, so a decline
    /// could refund the ETH while that XMR is already on its way and strand the claimer's own leg. FORBIDDEN.
    function testDeclineForbiddenAfterReady() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        bool fails;
        vm.prank(providerAddr());
        try escrow.decline() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a decline after ready must be refused");
        require(!escrow.refunded() && !escrow.claimed(), "the refusal must not change the state");
        require(address(escrow).balance == AMOUNT, "the funds must stay in the escrow");
    }

    /// @dev A CLOSED ORDER CANNOT BE DECLINED: neither after a claim nor after a refund.
    function testDeclineForbiddenWhenTheOrderIsClosed() public {
        NinseiEscrow claimedOne = fundedOrder();
        NinseiEscrow refundedOne = fundedOrder();
        vm.prank(LOCKER);
        claimedOne.markReady();
        vm.warp(MID);
        claimedOne.claim(HALF_CLAIMER);
        bool fails;
        vm.prank(providerAddr());
        try claimedOne.decline() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a claimed order cannot be declined");

        vm.warp(T1);
        refundedOne.refund(HALF_LOCKER);
        vm.prank(providerAddr());
        try refundedOne.decline() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a refunded order cannot be declined");
    }

    /// @dev THE CLAIM WINDOW, WITHOUT A MARK: a claim is valid here, and so is a decline - both unwind the order,
    /// so the decline closes it in the locker's favour and the claim is then refused.
    function testDeclineClosesTheOrderInTheClaimWindow() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(MID); // [readyBy, t1): a claim is valid even without the mark (#88)
        require(!escrow.ready(), "the stand must carry no mark");
        vm.prank(providerAddr());
        escrow.decline();
        require(escrow.refunded(), "the decline must close the order");
        require(address(escrow).balance == 0, "the balance must return to the locker");
        bool fails;
        try escrow.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a declined order cannot be claimed");
    }

    function testClosedOrderStaysClosed() public {
        NinseiEscrow claimedOne = fundedOrder();
        NinseiEscrow refundedOne = fundedOrder();
        vm.prank(LOCKER);
        claimedOne.markReady();
        vm.warp(MID);
        claimedOne.claim(HALF_CLAIMER);
        vm.warp(T1);
        bool fails;
        try claimedOne.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "refund after claim must be rejected");

        vm.warp(T1);
        refundedOne.refund(HALF_LOCKER);
        vm.warp(MID);
        vm.prank(LOCKER);
        try refundedOne.markReady() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a closed order cannot be re-armed");
    }

    /// @dev REENTRY does not take twice. The quote's owner is the ATTACKER contract (it is `claimer`),
    /// while a delegated key signs the quote - this checks both the reentry protection and that a provider
    /// may be a contract with a separate key.
    function testReentrantClaimerCannotTakeTwice() public {
        ReentrantClaimer attacker = new ReentrantClaimer();
        TestRegistry(registry).setProviderOf(providerAddr(), address(attacker));
        OrderQuote.Quote memory q =
            mkQuote(address(attacker), providerAddr(), LOCKER, address(attacker), AMOUNT, 0, FEE_TO, VALID_UNTIL, 5);
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        attacker.setEscrow(escrow);
        attacker.setHalf(HALF_CLAIMER);

        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(attacker.claimAgainReverted(), "re-entrant claim must be rejected");
        require(address(escrow).balance == 0, "escrow must be empty");
    }

    /// @dev A REFUSING CLAIMER STILL HALTS SETTLEMENT (boundary I9): the payment to the claimer is direct,
    /// and a wallet that does not accept ETH drops `claim` entirely. This is a DEAL SIDE's refusal, not the
    /// fee's: the fee goes to the cashier and creates no such branch.
    function testRefusingTakerStopsClaim() public {
        RefusingTaker refusing = new RefusingTaker();
        TestRegistry(registry).setProviderOf(providerAddr(), address(refusing));
        OrderQuote.Quote memory q =
            mkQuote(address(refusing), providerAddr(), LOCKER, address(refusing), AMOUNT, 0, FEE_TO, VALID_UNTIL, 6);
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        bool fails;
        try escrow.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a taker refusing ETH must stop the claim");
        (bool funded, bool claimed, bool refunded, uint256 balance) = escrow.status();
        require(funded && !claimed && !refunded && balance == AMOUNT, "the whole claim must be rolled back");
    }

    /// @dev THE GENERAL CASE OF BOUNDARY I9: the LOCKER refuses to accept ETH - `refund` drops.
    function testRefusingLockerBricksRefundAndHidesTheHalf() public {
        RefusingTaker refusingLocker = new RefusingTaker();
        // The refusing side itself is named the provider, while a delegated key signs the quote:
        // this is how the registry is checked - it ties the signing key to the provider's address.
        TestRegistry(registry).setProviderOf(providerAddr(), address(refusingLocker));
        OrderQuote.Quote memory q = mkQuote(
            address(refusingLocker), providerAddr(), address(refusingLocker), USER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 7
        );
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createSigned(q, r, s, v, AMOUNT);
        require(escrow.locker() == address(refusingLocker), "the refusing contract must be the locker");
        vm.warp(T1);
        bool fails;
        vm.prank(STRANGER);
        try escrow.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a locker refusing ETH must stop the refund");
        require(
            escrow.revealedHalf() == bytes32(0) && !escrow.revealedByClaimer(),
            "the locker half must NOT be published - the counterparty cannot assemble the key"
        );
    }

    // =====================================================================================
    // 4) THE FEE: FROM THE ORDER CONDITIONS, PAID BY THE USER, GOING TO THE CASHIER
    // =====================================================================================

    /// @dev A BUY: the fee is paid ON TOP of the user-locker's deposit. The claimer receives exactly the
    /// order amount, the fee is CREDITED to the recipient in the cashier, and the escrow is empty.
    function testBuyFeeIsPaidOnTopAndCredited() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        require(
            escrow.fee() == fee && escrow.feeBps() == FEE_BPS && escrow.feeRecipient() == FEE_TO,
            "the fee, rate and recipient must come from the order terms"
        );
        require(escrow.feeOnTop(), "a buy pays the fee on top of the deposit");
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT + fee, "the escrow must hold amount + fee");

        // EXACTLY THE ORDER AMOUNT (without the fee) IS NOT ACCEPTED.
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool rejected;
        rejected = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(rejected, "the order amount alone must be rejected when a fee applies");

        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "the claimer must get exactly the order amount");
        require(vault.balanceOf(FEE_TO) == fee, "the fee must be credited to the recipient in the vault");
        require(FEE_TO.balance == 0, "nothing may be sent to the recipient directly");
        require(address(escrow).balance == 0, "the escrow must be empty after the claim");
    }

    /// @dev A SELL: the fee is DEDUCTED FROM THE PAYMENT to the user-claimer. The locker (the provider) deposits
    /// exactly the order amount, the claimer receives the amount minus the fee, and the difference is in the recipient's cashier.
    function testSellFeeIsDeductedFromPayoutAndCredited() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedSell(FEE_BPS, FEE_TO);
        require(!escrow.feeOnTop(), "a sell deducts the fee from the payout");
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the maker must deposit exactly the order amount");

        // AN AMOUNT DIFFERENT FROM THE QUOTE IS REJECTED - including amount + fee.
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool rejected;
        rejected = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT + fee);
        require(rejected, "a sell must deposit exactly the quoted amount");

        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT - fee, "the taker must receive amount - fee");
        require(vault.balanceOf(FEE_TO) == fee, "the fee must be credited to the recipient in the vault");
        require(FEE_TO.balance == 0, "nothing may be sent to the recipient directly");
        require(address(escrow).balance == 0, "the escrow must be empty after the claim");
    }

    /// @dev A ZERO RATE IS LEGAL, and no recipient is needed then.
    function testZeroFeeIsLegal() public {
        NinseiEscrow buy = fundedBuy(0, address(0));
        // WE PREPARE BOTH ORDERS BEFORE SHIFTING TIME: the mark window closes at readyBy, and the run has a single clock.
        NinseiEscrow sell = fundedSell(0, address(0));
        require(buy.fee() == 0 && buy.feeBps() == 0, "a zero rate must mean a zero fee");
        vm.prank(LOCKER);
        buy.markReady();
        vm.prank(providerAddr());
        sell.markReady();
        vm.warp(MID);
        buy.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "a zero fee must not change the payout");
        sell.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT, "a zero fee must not reduce the payout");
    }

    /// @dev THE CAP IS A SINGLE ESCROW CONSTANT, 200 bps (2%). Exactly at the cap - accepted, above - not.
    function testFeeRateIsCappedAtTheSingleConstant() public {
        require(NinseiEscrow(fundedOrder()).MAX_FEE_BPS() == 200, "the cap must be the agreed 2%");

        // WE DEPOSIT A CERTAINLY VALID AMOUNT (amount + fee at the 201 rate): then the only reason to refuse is
        // the cap. Otherwise the refusal would come from a wrong deposit, and removing the cap would look green.
        OrderQuote.Quote memory over = buyQuote(AMOUNT, 201, FEE_TO);
        uint256 overNeed = AMOUNT + AMOUNT * 201 / 10000;
        vm.deal(address(this), overNeed * 2);
        bool fails;
        fails = !tryCreate(over, commitOf(HALF_LOCKER), overNeed);
        require(fails, "a rate above the cap must be rejected");

        NinseiEscrow atCap = fundedBuy(200, FEE_TO);
        require(atCap.feeBps() == 200, "exactly at the cap must be accepted");
    }

    /// @dev THE FEE VALUE IN THE QUOTE IS CHECKED AGAINST THE FORMULA: a signed `fee` cannot disagree with the rate.
    function testFeeAmountMustMatchTheRate() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.fee = q.fee + 1;
        expectBadFee(q);
    }

    /// @dev AN EMPTY RECIPIENT WITH A NON-ZERO RATE IS A BROKEN ORDER: the claim would have nowhere to credit the fee.
    function testZeroRecipientWithNonZeroRateIsRejected() public {
        expectBadFee(buyQuote(AMOUNT, FEE_BPS, address(0)));
    }

    /// @dev THE FEE ROUNDS DOWN, WORKED BY HAND: 333,333 wei at 30 bps is 9,999,990 / 10,000 = 999.999 wei, so the
    /// signed fee is 999. A quote that says 1,000 is refused, and so is a fee far above the 2% cap in wei under a rate
    /// inside it. The deposit always matches the quoted fee, so only the fee check can refuse.
    function testFeeMustEqualTheRoundedDownRate() public {
        OrderQuote.Quote memory q = buyQuote(333_333, 30, FEE_TO);
        q.fee = 999;
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), 333_333 + 999);
        require(escrow.fee() == 999, "999 wei is the rounded-down fee");

        q = buyQuote(333_333, 30, FEE_TO);
        q.fee = 1_000;
        expectBadFee(q);
        q = buyQuote(AMOUNT, 30, FEE_TO);
        q.fee = 0.5 ether;
        expectBadFee(q);

        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == 333_333, "a buy pays the claimer the whole amount");
        require(vault.balanceOf(FEE_TO) == 999, "the recipient is credited the rounded-down fee");
    }

    /// @dev A BUY DEPOSITS `amount + fee`. Funding exactly that keeps WrongAmount out of the way, so the refusal can
    /// only come from the fee check; with `amount` alone a missing fee guard would still look green.
    function expectBadFee(OrderQuote.Quote memory q) private {
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        uint256 deposit = q.amount + q.fee;
        vm.deal(q.locker, deposit);
        vm.prank(q.locker);
        vm.expectRevert(NinseiEscrow.BadFee.selector);
        factory.createOrderAndFund{value: deposit}(q, r, s, v);
    }

    /// @dev A FAILED DEAL COSTS NOTHING: the refund returns everything deposited, the cashier is untouched.
    function testRefundIsFreeAndLeavesTheVaultUntouched() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT + fee, "the depositor must get the amount AND the fee back");
        require(vault.balanceOf(FEE_TO) == 0, "no fee may be taken from a swap that did not happen");
    }

    /// @dev THE FEE IS SEALED IN THE CONDITIONS DIGEST TOGETHER WITH THE REGISTRY: what is compared is not "two orders
    /// gave different hashes" (true for ANY two escrows - the address is in the formula), but the hash of a LIVE order
    /// against a hash computed here from its fields.
    function testRegistryRateAndRecipientAreSealedInTermsHash() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);

        bytes32 want = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(FEE_BPS),
                fee,
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        bytes32 otherRegistry = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                STRANGER,
                address(vault),
                uint16(FEE_BPS),
                fee,
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        bytes32 otherRate = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(FEE_BPS + 1),
                fee,
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        bytes32 otherRecipient = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(FEE_BPS),
                fee,
                STRANGER,
                uint256(0),
                XMR_AMOUNT
            )
        );

        require(escrow.termsHash() == want, "the snapshot must cover the registry, the rate, the fee and the recipient");
        require(escrow.termsHash() != otherRegistry, "another registry must hash differently");
        require(escrow.termsHash() != otherRate, "another rate must hash differently");
        require(escrow.termsHash() != otherRecipient, "another recipient must hash differently");
    }

    /// @dev THE LOCKER'S VIEW POINT IS SEALED IN THE DIGEST - a check with teeth (the same logic as before).
    function testViewPointLockerIsSealedInTermsHash() public {
        NinseiEscrow escrow = fundedOrder();
        bytes32 otherView = keccak256("other-view-point");
        bytes32 own = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(0),
                uint256(0),
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        bytes32 other = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                otherView,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(0),
                uint256(0),
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        require(own != other, "the encoding must react to the view point");
        require(escrow.edViewPointLocker() == PT_VIEW_LOCKER, "the view point must be stored in the order");
        require(escrow.termsHash() == own, "the snapshot must cover the view point (V_a)");
        require(escrow.termsHash() != other, "an order differing only in the view point must hash differently");
    }

    /// @dev THE FORMER RATE/RECIPIENT NAMES (read by the node) answer the same as the primary ones.
    function testProviderFeeAliases() public {
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        require(escrow.providerFeeBps() == escrow.feeBps(), "the alias must repeat the rate");
        require(escrow.providerFeeRecipient() == escrow.feeRecipient(), "the alias must repeat the recipient");
    }

    // =====================================================================================
    // 5) THE CASHIER: OWNERLESS, PER RECIPIENT, WITHDRAWN BY THE RECIPIENT THEMSELVES
    // =====================================================================================

    /// @dev A RECIPIENT THAT DOES NOT ACCEPT ETH DOES NOT BREAK THE CLAIM (doc 52 §13): the fee is CREDITED to
    /// the cashier rather than sent. The breaking run - replacing the credit with an immediate send - reddens this test.
    function testRefusingRecipientDoesNotBreakTheClaim() public {
        RefusingTaker refusing = new RefusingTaker();
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, payable(address(refusing)));
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "the claimer must be paid in full");
        require(vault.balanceOf(address(refusing)) == fee, "the fee must be credited even though the wallet refuses");

        // And such a recipient cannot withdraw it either - but that touches no order.
        vm.prank(address(refusing));
        bool fails;
        try vault.withdraw() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a refusing wallet cannot withdraw");
        require(vault.balanceOf(address(refusing)) == fee, "a failed withdrawal must leave the accrual intact");
    }

    /// @dev WITHDRAWAL BY THE RECIPIENT THEMSELVES: only they, and only their own.
    function testRecipientWithdrawsItsOwnAccrualOnly() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);

        // An outsider and another recipient cannot take someone else's.
        vm.prank(STRANGER);
        bool fails;
        try vault.withdraw() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a stranger must not withdraw");
        require(vault.balanceOf(FEE_TO) == fee, "the accrual must stay with its recipient");

        vm.prank(FEE_TO);
        vault.withdraw();
        require(FEE_TO.balance == fee, "the recipient must receive exactly its accrual");
        require(vault.balanceOf(FEE_TO) == 0, "the accrual must be zeroed");
        require(address(vault).balance == 0, "the vault must be empty");
    }

    /// @dev TWO DEALS - TWO CREDITS TO ONE RECIPIENT: the cashier sums per recipient, not per order.
    function testVaultAccumulatesAcrossOrders() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow first = fundedBuy(FEE_BPS, FEE_TO);
        NinseiEscrow second = fundedBuy(FEE_BPS, FEE_TO);
        vm.prank(LOCKER);
        first.markReady();
        vm.prank(LOCKER);
        second.markReady();
        vm.warp(MID);
        first.claim(HALF_CLAIMER);
        second.claim(HALF_CLAIMER);
        require(vault.balanceOf(FEE_TO) == 2 * fee, "the vault must accumulate per recipient");
    }

    /// @dev A RECIPIENT THAT RE-ENTERS `withdraw` TAKES ITS OWN CREDIT ONCE, and another recipient's credit stays whole.
    /// 1 ether at 30 bps is 0.003 ether per order, so the vault holds 0.006 ether before either withdrawal.
    function testReentrantFeeRecipientTakesOnlyItsOwnCredit() public {
        ReentrantFeeRecipient recipient = new ReentrantFeeRecipient(vault);
        NinseiEscrow honest = fundedBuy(30, FEE_TO);
        NinseiEscrow hostile = fundedBuy(30, address(recipient));
        vm.warp(MID);
        honest.claim(HALF_CLAIMER);
        hostile.claim(HALF_CLAIMER);
        require(address(vault).balance == 0.006 ether, "both fees must be in the vault");

        recipient.pull();
        require(address(recipient).balance == 0.003 ether, "the re-entrant recipient must take only its own fee");
        require(vault.balanceOf(address(recipient)) == 0, "its withdrawn credit must be zero");
        require(address(vault).balance == 0.003 ether, "the other fee must stay in the vault");
        require(vault.balanceOf(FEE_TO) == 0.003 ether, "the other credit must stay whole");

        vm.prank(FEE_TO);
        vault.withdraw();
        require(FEE_TO.balance == 0.003 ether, "the other recipient must still withdraw its fee");
        require(address(vault).balance == 0, "the vault must be empty");
    }

    // =====================================================================================
    // 6) RESCUING SURPLUS (logic unchanged)
    // =====================================================================================

    function expectEthRescueRevert(bytes4 selector, address caller, NinseiEscrow escrow) private {
        vm.prank(caller);
        vm.expectRevert(selector);
        escrow.rescueStrayEth();
    }

    function expectTokenRescueRevert(bytes4 selector, address caller, NinseiEscrow escrow, address token) private {
        vm.prank(caller);
        vm.expectRevert(selector);
        escrow.rescueToken(token);
    }

    function testRescueRefusedWhileOrderIsOpen() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        uint256 lockerBefore = LOCKER.balance;
        vm.deal(address(escrow), AMOUNT + EXTRA);
        require(address(escrow).balance == AMOUNT + EXTRA, "the stand must hold stray ETH");
        expectEthRescueRevert(NinseiEscrow.NotClosed.selector, STRANGER, escrow);
        require(address(escrow).balance == AMOUNT + EXTRA, "the stray ETH must stay in escrow");
        require(LOCKER.balance == lockerBefore, "the locker must not receive a single wei");

        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "the claimer must receive exactly the order amount");
        require(address(escrow).balance == EXTRA, "the stray ETH must wait for the rescue path");

        uint256 lockerBeforeRescue = LOCKER.balance;
        vm.prank(STRANGER);
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBeforeRescue + EXTRA, "the stray ETH must go to the locker");
        require(address(escrow).balance == 0, "escrow must be empty after the rescue");
    }

    function testRescueAfterRefundGoesToLocker() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT, "refund must have paid the locker");
        vm.deal(address(escrow), EXTRA);
        uint256 lockerBefore = LOCKER.balance;
        uint256 callerBefore = STRANGER.balance;
        vm.prank(STRANGER);
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBefore + EXTRA, "the stray ETH must go to the locker");
        require(STRANGER.balance == callerBefore, "the caller must not receive anything");
    }

    function testRescueAfterClaimGoesToLocker() public {
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(address(escrow).balance == 0, "claim must have emptied the escrow");
        vm.deal(address(escrow), EXTRA);
        uint256 lockerBefore = LOCKER.balance;
        vm.prank(providerAddr());
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBefore + EXTRA, "after a claim the stray ETH must go to the locker");
    }

    function testRescueWithNothingReverts() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectEthRescueRevert(NinseiEscrow.NothingToRescue.selector, STRANGER, escrow);
    }

    function testTokenRescueRefusedWhileOrderIsOpen() public {
        TestToken token = new TestToken();
        NinseiEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        token.mint(address(escrow), TOKEN_AMOUNT);
        expectTokenRescueRevert(NinseiEscrow.NotClosed.selector, STRANGER, escrow, address(token));
        require(token.balanceOf(address(escrow)) == TOKEN_AMOUNT, "the tokens must stay in escrow");
        require(token.balanceOf(LOCKER) == 0, "the locker must not receive a single atom");
        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "the claimer must still be paid in full");
    }

    function testTokenRescueAfterCloseGoesToLocker() public {
        TestToken token = new TestToken();
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT, "refund must have paid the locker");
        token.mint(address(escrow), TOKEN_AMOUNT);
        uint256 callerBefore = token.balanceOf(STRANGER);
        vm.prank(STRANGER);
        escrow.rescueToken(address(token));
        require(token.balanceOf(LOCKER) == TOKEN_AMOUNT, "the tokens must go to the locker");
        require(token.balanceOf(STRANGER) == callerBefore, "the caller must not receive anything");
    }

    function testTokenRescueRejectsNonToken() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(NinseiEscrow.BadToken.selector, STRANGER, escrow, address(0));
        expectTokenRescueRevert(NinseiEscrow.BadToken.selector, STRANGER, escrow, STRANGER);
        RefusingTaker noBalance = new RefusingTaker();
        expectTokenRescueRevert(NinseiEscrow.BadToken.selector, STRANGER, escrow, address(noBalance));
        expectTokenRescueRevert(NinseiEscrow.BadToken.selector, STRANGER, escrow, address(0x02));
    }

    function testTokenRescueRefusesLyingToken() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(NinseiEscrow.TransferFailed.selector, STRANGER, escrow, address(new LyingToken()));
        expectTokenRescueRevert(
            NinseiEscrow.TransferFailed.selector, STRANGER, escrow, address(new TokenWithoutTransfer())
        );
    }

    function testTokenRescueWithNothingReverts() public {
        TestToken token = new TestToken();
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(NinseiEscrow.NothingToRescue.selector, STRANGER, escrow, address(token));
    }

    function testReentrantTokenCannotReenterMoneyPaths() public {
        NinseiEscrow escrow = fundedOrder();
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(escrow.refunded(), "the order must be closed before a token rescue");

        ReentrantToken token = new ReentrantToken();
        token.setTarget(escrow);
        token.mint(address(escrow), TOKEN_AMOUNT);
        escrow.rescueToken(address(token));

        require(token.transferCount() == 1, "the reentrant token moved the balance more than once");
        require(token.balanceOf(LOCKER) == TOKEN_AMOUNT, "the locker must receive the token balance");
        require(token.balanceOf(address(escrow)) == 0, "the escrow must keep no token balance");
        require(!token.unexpectedSuccess(), "a reentrant callback changed an order money path");
        require(escrow.refunded() && !escrow.claimed(), "a reentrant callback changed the order state");
    }

    // =====================================================================================
    // 7) THE FACTORY
    // =====================================================================================

    /// @dev `OrderCreated` carries the XMR amount in BULK (#32). A recovery page can then match every order from
    /// the factory's logs without an `eth_getCode` per escrow, which would link a person's orders by IP.
    function testOrderCreatedCarriesXmrAmount() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this);
        q.xmrAmount = XMR_AMOUNT;
        q.salt = keccak256("order-xmr-amount");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));

        vm.deal(address(this), AMOUNT);
        vm.recordLogs();
        freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "OrderCreated(address,address,address,bytes32,bytes32,bytes32,bytes32,bytes32,uint256,uint256,uint64,uint64,bytes32,address,address,address)"
        );
        bool found = false;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(freshFactory) || logs[i].topics[0] != topic) continue;
            found = true;
            (,,,,, uint256 amount, uint256 xmrAmount, uint64 readyBy,,,,,) = abi.decode(
                logs[i].data,
                (
                    bytes32,
                    bytes32,
                    bytes32,
                    bytes32,
                    bytes32,
                    uint256,
                    uint256,
                    uint64,
                    uint64,
                    bytes32,
                    address,
                    address,
                    address
                )
            );
            require(amount == AMOUNT, "OrderCreated: amount");
            require(xmrAmount == XMR_AMOUNT, "OrderCreated: xmrAmount");
            require(readyBy == q.readyBy, "OrderCreated: readyBy");
        }
        require(found, "OrderCreated was not emitted");
    }

    /// @dev THE RECOVERY EVENT INTERFACE IS A CONTRACT, NOT AN IMPLEMENTATION DETAIL. A recovery page scans
    /// `HalfRevealed(bytes32,bool)`, `Ready(address)` and `Declined(address)` by topic over a block range and takes
    /// the escrow from `log.address`; it never sends an escrow address list to the RPC. This test pins the three
    /// signatures, the indexed fields and the emitter. A change here must be a deliberate, versioned contract change
    /// with the SDK/page updated in the same release.
    function testRecoveryEventInterfaceIsStable() public {
        bytes32 halfTopic = keccak256("HalfRevealed(bytes32,bool)");
        bytes32 readyTopic = keccak256("Ready(address)");
        bytes32 declinedTopic = keccak256("Declined(address)");

        // HalfRevealed: no indexed fields; data is the half and the byClaimer flag.
        // Every order is created before any warp: the factory refuses a quote whose readyBy is already past.
        NinseiEscrow claimed = fundedOrder();
        NinseiEscrow marked = fundedOrder();
        NinseiEscrow declined = fundedSell(0, FEE_TO);

        vm.prank(LOCKER);
        claimed.markReady();

        // Ready: one indexed address; the funding path also emits Ready(address(0)) as a deposit marker and is not
        // the mark this test is about.
        vm.prank(LOCKER);
        vm.recordLogs();
        marked.markReady();
        Vm.Log[] memory readyLogs = vm.getRecordedLogs();
        bool sawReady = false;
        for (uint256 i = 0; i < readyLogs.length; i++) {
            Vm.Log memory entry = readyLogs[i];
            if (entry.emitter != address(marked) || entry.topics.length != 2 || entry.topics[0] != readyTopic) {
                continue;
            }
            if (entry.topics[1] != bytes32(uint256(uint160(address(LOCKER))))) continue;
            sawReady = true;
            require(entry.data.length == 0, "Ready: data");
        }
        require(sawReady, "Ready was not emitted by the escrow");

        // Declined: one indexed claimer; no half and no extra data.
        vm.prank(USER);
        vm.recordLogs();
        declined.decline();
        Vm.Log[] memory declinedLogs = vm.getRecordedLogs();
        bool sawDeclined = false;
        for (uint256 i = 0; i < declinedLogs.length; i++) {
            Vm.Log memory entry = declinedLogs[i];
            if (entry.emitter != address(declined) || entry.topics.length != 2 || entry.topics[0] != declinedTopic) {
                continue;
            }
            if (entry.topics[1] != bytes32(uint256(uint160(address(USER))))) continue;
            sawDeclined = true;
            require(entry.data.length == 0, "Declined: data");
        }
        require(sawDeclined, "Declined was not emitted by the escrow");

        vm.warp(MID);
        vm.recordLogs();
        claimed.claim(HALF_CLAIMER);
        Vm.Log[] memory claimLogs = vm.getRecordedLogs();
        bool sawHalf = false;
        for (uint256 i = 0; i < claimLogs.length; i++) {
            Vm.Log memory entry = claimLogs[i];
            if (entry.emitter != address(claimed) || entry.topics.length != 1 || entry.topics[0] != halfTopic) {
                continue;
            }
            sawHalf = true;
            (bytes32 half, bool byClaimer) = abi.decode(entry.data, (bytes32, bool));
            require(half == HALF_CLAIMER, "HalfRevealed: half");
            require(byClaimer, "HalfRevealed: byClaimer");
        }
        require(sawHalf, "HalfRevealed was not emitted by the escrow");
    }

    function testFactoryPredictsAndFundsInOneTx() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this); // on the factory, msg.sender deposits
        q.salt = keccak256("order-1");
        // A SIGNATURE UNDER THE FACTORY'S DOMAIN: the escrow takes verifyingContract = msg.sender, that is, the factory address.
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));

        address predicted = freshFactory.predict(q, r, s, v);
        vm.deal(address(this), AMOUNT);
        address created = freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
        require(created == predicted, "predict must match createOrderAndFund");

        NinseiEscrow escrow = NinseiEscrow(payable(created));
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "one-transaction funding must work");
        require(escrow.edPointClaimer() == PT_CLAIMER, "the claimer point must be stored");
        // THE CASHIER IS THE ONE VAULT OF THIS FACTORY, named by the quote and bound to it at birth.
        require(escrow.cashier() == freshFactory.cashier(), "the escrow must use the factory's vault");
    }

    /// @dev ONLY THE LOCKER NAMED IN THE QUOTE MAY DEPOSIT: otherwise one party would send the money while the
    /// `locker` role went to another.
    function testFactoryRejectsFunderThatIsNotTheQuotedLocker() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO); // q.locker == LOCKER, while the test deposits
        q.cashier = freshFactory.cashier();
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));
        vm.deal(address(this), AMOUNT);
        vm.expectRevert(NinseiEscrowFactory.NotLocker.selector);
        freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
    }

    function testFactoryRejectsZeroValue() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));
        vm.expectRevert(NinseiEscrowFactory.NothingToFund.selector);
        freshFactory.createOrderAndFund(q, r, s, v);
    }

    // =====================================================================================
    // TOKEN FUNDING: ONE TRANSACTION, EXACT OUTPUT, NO TOKEN OR NATIVE COIN LEFT BEHIND
    // =====================================================================================

    function newTokenFunding(uint256 maxIn)
        private
        returns (FundingToken token, FundingWeth weth, FundingRouter router)
    {
        token = new FundingToken();
        weth = new FundingWeth();
        router = new FundingRouter();
        vm.deal(address(weth), 100 ether);
        token.mint(LOCKER, 1_000_000_000);
        vm.prank(LOCKER);
        token.approve(address(factory), maxIn);
    }

    function tokenFundingFor(FundingToken token, FundingWeth weth, FundingRouter router, uint256 maxIn)
        private
        pure
        returns (NinseiEscrowFactory.TokenFunding memory)
    {
        return NinseiEscrowFactory.TokenFunding({
            token: address(token),
            weth: address(weth),
            router: address(router),
            fee: 3000,
            maxTokenIn: maxIn,
            sqrtPriceLimitX96: 0
        });
    }

    function expectTokenFundingRevert(
        OrderQuote.Quote memory q,
        bytes32 r,
        bytes32 s,
        uint8 v,
        NinseiEscrowFactory.TokenFunding memory funding,
        bytes4 selector
    ) private {
        vm.prank(q.locker);
        vm.expectRevert(selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
    }

    function tryTokenFunding(
        OrderQuote.Quote memory q,
        bytes32 r,
        bytes32 s,
        uint8 v,
        NinseiEscrowFactory.TokenFunding memory funding
    ) private returns (bool succeeded) {
        vm.prank(q.locker);
        try factory.createOrderAndFundWithToken(q, r, s, v, funding) returns (address) {
            succeeded = true;
        } catch {
            succeeded = false;
        }
    }

    function testTokenFundingCreatesAndFundsInOneTransaction() public {
        uint256 maxIn = 300_000_000;
        uint256 usedIn = 250_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(usedIn);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        uint256 required = AMOUNT + AMOUNT * FEE_BPS / 10000;
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        uint256 ethBefore = address(factory).balance;
        address predicted = factory.predict(q, r, s, v);

        vm.prank(LOCKER);
        address created = factory.createOrderAndFundWithToken(q, r, s, v, funding);

        require(created == predicted, "predict must match createOrderAndFundWithToken");
        require(token.balanceOf(LOCKER) == 1_000_000_000 - usedIn, "the locker pays exactly what the swap used");
        require(token.balanceOf(address(factory)) == 0, "the factory keeps no token");
        require(token.allowance(address(factory), address(router)) == 0, "the router allowance is reset");
        require(address(factory).balance == ethBefore, "the factory keeps no native coin");
        require(address(created).balance == required, "the escrow holds exactly amount plus fee");
        NinseiEscrow escrow = NinseiEscrow(payable(created));
        (bool funded,,, uint256 balance) = escrow.status();
        require(funded && balance == required, "the escrow must be funded");
        require(escrow.locker() == LOCKER && escrow.claimer() == providerAddr(), "roles must be preserved");
        require(router.lastTokenIn() == address(token) && router.lastTokenOut() == address(weth), "token route");
        require(router.lastFee() == 3000 && router.lastRecipient() == address(factory), "route fee and recipient");
        require(router.lastAmountOut() == required && router.lastAmountInMaximum() == maxIn, "exact output");
    }

    function testTokenFundingRefusesFunderThatIsNotTheQuotedLocker() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        vm.prank(STRANGER);
        vm.expectRevert(NinseiEscrowFactory.NotLocker.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "no token moves for a wrong funder");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "no escrow is born for a wrong funder");
    }

    function testTokenFundingRefusesSellDirection() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = sellQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        vm.prank(q.locker);
        vm.expectRevert(NinseiEscrowFactory.TokenFundingOnlyBuy.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(q.locker) == 0, "a sale direction moves no token");
    }

    function testTokenFundingRefusesNativeCoin() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        vm.deal(LOCKER, 1 ether);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.NativeNotAccepted.selector);
        factory.createOrderAndFundWithToken{value: 1}(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "no token moves beside native coin");
    }

    function testTokenFundingRefusesBadFundingParameters() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);

        NinseiEscrowFactory.TokenFunding memory bad = funding;
        bad.token = address(0);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.weth = address(0);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.token = address(weth);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.token = address(0xBEEF);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.router = address(0);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.RouterHasNoCode.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.weth = address(0xBEEF);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.WethHasNoCode.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.maxTokenIn = 0;
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.MaxTokenInZero.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.maxTokenIn = 2_000_000_000;
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenTransferFailed.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.token = address(factory);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        bad = tokenFundingFor(token, weth, router, maxIn);
        bad.weth = address(router);
        expectTokenFundingRevert(q, r, s, v, bad, NinseiEscrowFactory.TokenNotSupported.selector);

        require(token.balanceOf(LOCKER) == 1_000_000_000, "no bad parameter moves token");
        require(address(factory).balance == 0, "no bad parameter leaves native coin");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "no bad parameter creates an escrow");
    }

    function testTokenFundingRejectsInvalidQuoteAtomically() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        OrderQuote.Quote memory tampered = q;
        tampered.amount += 1;
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrow.BadSignature.selector);
        factory.createOrderAndFundWithToken(tampered, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "the swap and refund roll back");
        require(token.balanceOf(address(factory)) == 0, "the factory keeps no token after the rollback");
        require(weth.balanceOf(address(factory)) == 0, "the factory keeps no wrapped native after the rollback");
        require(address(factory).balance == 0, "the factory keeps no native coin after the rollback");
        require(factory.escrowBySaltFor(LOCKER, tampered.salt) == address(0), "no escrow is born on a bad quote");
    }

    function testTokenFundingRouterFailureRollsBack() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        router.setRefuse(true);
        require(!tryTokenFunding(q, r, s, v, funding), "a refused swap must fail the order");
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a refused swap returns the token");
        require(address(factory).balance == 0, "a refused swap leaves no native coin");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "a refused swap creates no escrow");

        router.setRefuse(false);
        weth.setRefuseWithdraw(true);
        require(!tryTokenFunding(q, r, s, v, funding), "a refused unwrap must fail the order");
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a refused unwrap returns the token");
        require(weth.balanceOf(address(factory)) == 0, "a refused unwrap leaves no wrapped native");
        require(address(factory).balance == 0, "a refused unwrap leaves no native coin");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "a refused unwrap creates no escrow");
    }

    function testTokenFundingRefusesReentrantTokenFunding() public {
        uint256 maxIn = 300_000_000;
        uint256 usedIn = 250_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(usedIn);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        bytes memory reentry =
            abi.encodeWithSelector(NinseiEscrowFactory.createOrderAndFundWithToken.selector, q, r, s, v, funding);
        router.setReenter(address(factory), reentry);
        vm.prank(LOCKER);
        address created = factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(created.code.length > 0, "the outer funding still completes");
        require(router.reenterCalled() && !router.reenterOk(), "the inner funding must be refused");
        require(
            router.reenterSelector() == NinseiEscrowFactory.TokenFundingReentrant.selector,
            "the inner funding must hit the token funding lock"
        );
        require(token.balanceOf(LOCKER) == 1_000_000_000 - usedIn, "the outer swap keeps its exact accounting");
    }

    function testTokenFundingWithPermitNeedsNoPriorApproval() public {
        uint256 maxIn = 300_000_000;
        uint256 usedIn = 250_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(usedIn);
        address permitUser = vm.addr(PERMIT_PK);
        token.mint(permitUser, 1_000_000_000);
        OrderQuote.Quote memory q = mkQuote(
            providerAddr(), providerAddr(), permitUser, providerAddr(), AMOUNT, FEE_BPS, FEE_TO, VALID_UNTIL, 1
        );
        (bytes32 qr, bytes32 qs, uint8 qv) = signFor(q, address(factory));
        uint256 deadline = block.timestamp + 1000;
        bytes32 digest = token.permitDigest(permitUser, address(factory), maxIn, deadline);
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(PERMIT_PK, digest);
        NinseiEscrowFactory.TokenPermit memory permit =
            NinseiEscrowFactory.TokenPermit({deadline: deadline, v: pv, r: pr, s: ps});
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        require(token.allowance(permitUser, address(factory)) == 0, "the permit path starts without an approval");

        vm.prank(permitUser);
        address created = factory.createOrderAndFundWithTokenPermit(q, qr, qs, qv, funding, permit);

        require(created.code.length > 0, "the permit funding must create the escrow");
        require(token.balanceOf(permitUser) == 1_000_000_000 - usedIn, "the user pays only the token the swap used");
        require(token.allowance(permitUser, address(factory)) == 0, "the permit allowance is consumed");
        require(token.balanceOf(address(factory)) == 0, "the factory keeps no token");
        require(token.allowance(address(factory), address(router)) == 0, "the router allowance is reset");
        require(address(created).balance == AMOUNT + AMOUNT * FEE_BPS / 10000, "the escrow holds amount plus fee");
        require(NinseiEscrow(payable(created)).locker() == permitUser, "the permit user is the locker");
    }

    function testTokenFundingPermitRejectsBadSignatureAndExpiredDeadline() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        address permitUser = vm.addr(PERMIT_PK);
        token.mint(permitUser, 1_000_000_000);
        OrderQuote.Quote memory q =
            mkQuote(providerAddr(), providerAddr(), permitUser, providerAddr(), AMOUNT, 0, FEE_TO, VALID_UNTIL, 1);
        (bytes32 qr, bytes32 qs, uint8 qv) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);

        uint256 deadline = block.timestamp + 1000;
        bytes32 digest = token.permitDigest(permitUser, address(factory), maxIn, deadline);
        (uint8 badV, bytes32 badR, bytes32 badS) = vm.sign(PROVIDER_PK, digest);
        NinseiEscrowFactory.TokenPermit memory badPermit =
            NinseiEscrowFactory.TokenPermit({deadline: deadline, v: badV, r: badR, s: badS});
        vm.prank(permitUser);
        vm.expectRevert(NinseiEscrowFactory.TokenPermitFailed.selector);
        factory.createOrderAndFundWithTokenPermit(q, qr, qs, qv, funding, badPermit);

        uint256 expired = block.timestamp - 1;
        bytes32 expiredDigest = token.permitDigest(permitUser, address(factory), maxIn, expired);
        (uint8 expiredV, bytes32 expiredR, bytes32 expiredS) = vm.sign(PERMIT_PK, expiredDigest);
        NinseiEscrowFactory.TokenPermit memory expiredPermit =
            NinseiEscrowFactory.TokenPermit({deadline: expired, v: expiredV, r: expiredR, s: expiredS});
        vm.prank(permitUser);
        vm.expectRevert(NinseiEscrowFactory.TokenPermitFailed.selector);
        factory.createOrderAndFundWithTokenPermit(q, qr, qs, qv, funding, expiredPermit);

        require(token.balanceOf(permitUser) == 1_000_000_000, "a bad permit moves no token");
        require(token.allowance(permitUser, address(factory)) == 0, "a bad permit grants no allowance");
        require(address(factory).balance == 0, "a bad permit leaves no native coin");
        require(factory.escrowBySaltFor(permitUser, q.salt) == address(0), "a bad permit creates no escrow");
    }

    function testTokenFundingRefusesFeeOnTransferToken() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        token.setTransferFromFee(true);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.TokenBalanceMismatch.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a fee-on-transfer token returns the whole token");
        require(token.balanceOf(address(factory)) == 0, "the factory keeps no token after the refusal");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "no escrow is born for a short token pull");
    }

    function testTokenFundingRefusesApprovalFailure() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        token.setRefuseApprove(true);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.TokenApprovalFailed.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a refused approve leaves the token untouched");
        require(token.balanceOf(address(factory)) == 0, "a refused approve leaves no token on the factory");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "a refused approve creates no escrow");
    }

    function testTokenFundingRejectsInconsistentRouterAndBalances() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);

        router.setUsedIn(250_000_000);
        router.setReportedUsedIn(maxIn + 1);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.TokenAccounting.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a lying router return rolls the token back");

        router.setReportedUsedIn(0);
        router.setUsedIn(maxIn);
        token.mint(address(factory), 5);
        router.setSiphonAmount(5);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.TokenAccounting.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(address(factory)) == 5, "the factory balance stays unchanged after the revert");

        router.setSiphonAmount(0);
        router.setUsedIn(250_000_000);
        token.setStickyDustTransfer(true);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.TokenAccounting.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(address(factory)) == 5, "a sticky refund leaves the factory unchanged after revert");
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a sticky refund returns the user token");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "no inconsistent balance creates an escrow");
    }

    function testTokenFundingRejectsWrongWithdrawAmount() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        weth.setWithdrawDelta(1);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.UnexpectedEth.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a wrong unwrap amount rolls the token back");
        require(address(factory).balance == 0, "a wrong unwrap amount leaves no native coin");
        require(factory.escrowBySaltFor(LOCKER, q.salt) == address(0), "a wrong unwrap amount creates no escrow");
    }

    function testTokenFundingRejectsZeroAmountQuote() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(0);
        OrderQuote.Quote memory q = buyQuote(0, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrowFactory.NothingToFund.selector);
        factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a zero quote moves no token");
    }

    function testTokenFundingRejectsUsedSalt() public {
        uint256 maxIn = 300_000_000;
        (FundingToken token, FundingWeth weth, FundingRouter router) = newTokenFunding(maxIn);
        router.setUsedIn(250_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = tokenFundingFor(token, weth, router, maxIn);
        NinseiEscrow existing = createSigned(q, r, s, v, AMOUNT);
        vm.prank(LOCKER);
        try factory.createOrderAndFundWithToken(q, r, s, v, funding) {
            revert("a used salt must not create the order twice");
        } catch (bytes memory reason) {
            require(bytes4(reason) == NinseiEscrowFactory.SaltAlreadyUsed.selector, "wrong refusal for a used salt");
        }
        require(token.balanceOf(LOCKER) == 1_000_000_000, "a used salt rolls the token back");
        require(token.balanceOf(address(factory)) == 0, "a used salt leaves no token on the factory");
        require(address(existing).balance == AMOUNT, "the existing escrow keeps its deposit");
    }

    function testTokenFundingWorksWithWethTransferStipend() public {
        uint256 maxIn = 300_000_000;
        uint256 usedIn = 250_000_000;
        FundingToken token = new FundingToken();
        FundingWethStipend weth = new FundingWethStipend();
        FundingRouter router = new FundingRouter();
        vm.deal(address(weth), 100 ether);
        token.mint(LOCKER, 1_000_000_000);
        vm.prank(LOCKER);
        token.approve(address(factory), maxIn);
        router.setUsedIn(usedIn);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrowFactory.TokenFunding memory funding = NinseiEscrowFactory.TokenFunding({
            token: address(token),
            weth: address(weth),
            router: address(router),
            fee: 3000,
            maxTokenIn: maxIn,
            sqrtPriceLimitX96: 0
        });
        vm.prank(LOCKER);
        address created = factory.createOrderAndFundWithToken(q, r, s, v, funding);
        require(created.code.length > 0, "the 2300-gas stipend receive must still fund the escrow");
        require(address(created).balance == AMOUNT + AMOUNT * FEE_BPS / 10000, "the stipend path funds the exact sum");
        require(token.balanceOf(LOCKER) == 1_000_000_000 - usedIn, "the stipend path charges only the used token");
    }

    function testFactoryRejectsDirectNativeCoinWithoutUnwrap() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(factory).call{value: 1 ether}("");
        require(!ok, "the factory must refuse native coin that is not an unwrap");
        require(address(factory).balance == 0, "the factory keeps no native coin");
    }

    function testSameTermsGiveSameAddress() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this);
        q.salt = keccak256("order-3");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));
        vm.deal(address(this), AMOUNT * 2);
        address first = freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
        address same = freshFactory.predict(q, r, s, v);
        require(first == same, "the same terms give the same address");
        require(NinseiEscrow(payable(first)).termsHash() != bytes32(0), "terms must be non-zero");
    }

    /// @dev ONE SALT, ONE FUNDED ORDER. The CREATE2 salt is the quote salt, but the conditions are part of the init
    /// code, so without this guard a second quote with the same salt would create a different escrow. The recovery
    /// key search keys on that salt; two orders there are indistinguishable.
    function testFactoryRejectsASecondOrderWithTheSameSalt() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q1 = buyQuote(AMOUNT, 0, FEE_TO);
        q1.cashier = freshFactory.cashier();
        q1.locker = address(this);
        q1.salt = keccak256("one-salt-order");
        (bytes32 r1, bytes32 s1, uint8 v1) = signFor(q1, address(freshFactory));
        vm.deal(address(this), AMOUNT * 3);
        address first = freshFactory.createOrderAndFund{value: AMOUNT}(q1, r1, s1, v1);
        require(freshFactory.escrowBySalt(q1.salt) == first, "the first order must reserve the salt");

        // ANOTHER BUY, SAME SALT: a distinct signed quote (another tip) still names the same search key.
        OrderQuote.Quote memory q2 = buyQuote(AMOUNT, 0, FEE_TO);
        q2.cashier = freshFactory.cashier();
        q2.locker = address(this);
        q2.salt = q1.salt;
        q2.claimTip = 1;
        (bytes32 r2, bytes32 s2, uint8 v2) = signFor(q2, address(freshFactory));
        try freshFactory.createOrderAndFund{value: AMOUNT}(q2, r2, s2, v2) {
            revert("a second buy with the same salt created an order");
        } catch (bytes memory reason) {
            require(bytes4(reason) == NinseiEscrowFactory.SaltAlreadyUsed.selector, "wrong second-buy refusal");
        }

        // THE OTHER SIDE WITH THE SAME SALT IS THE SAME REFUSAL.
        OrderQuote.Quote memory q3 = sellQuote(AMOUNT, 0, FEE_TO);
        q3.cashier = freshFactory.cashier();
        q3.locker = address(this);
        q3.salt = q1.salt;
        (bytes32 r3, bytes32 s3, uint8 v3) = signFor(q3, address(freshFactory));
        try freshFactory.createOrderAndFund{value: AMOUNT}(q3, r3, s3, v3) {
            revert("a sale with the same salt created an order");
        } catch (bytes memory reason) {
            require(bytes4(reason) == NinseiEscrowFactory.SaltAlreadyUsed.selector, "wrong sale refusal");
        }

        require(first.balance == AMOUNT, "the first deposit must stay intact");
        require(address(freshFactory).balance == 0, "the factory must keep no ETH");

        // A FRESH SALT IS STILL A NEW ORDER.
        OrderQuote.Quote memory q4 = buyQuote(AMOUNT, 0, FEE_TO);
        q4.cashier = freshFactory.cashier();
        q4.locker = address(this);
        q4.salt = keccak256("fresh-salt-order");
        (bytes32 r4, bytes32 s4, uint8 v4) = signFor(q4, address(freshFactory));
        address second = freshFactory.createOrderAndFund{value: AMOUNT}(q4, r4, s4, v4);
        require(second != first && freshFactory.escrowBySalt(q4.salt) == second, "a fresh salt must create an order");
    }

    /// @dev THE DEPOSITOR-BY-SIGNATURE PATH (`createOrderAndFundByDepositor`) AND ITS TWO TESTS WERE REMOVED
    /// (issue #7). The factory no longer has that path: `createOrderAndFund` - where the payer and the refund
    /// recipient are the same address - is the only way to birth an order. The subject of those tests is gone,
    /// and a silently deleted check would read as lost coverage; this note is their record.

    /// @dev THE CASHIER IS PART OF termsHash. The digest is compared against a MIRROR of the formula: remove the
    /// cashier from termsHash in the contract - and this equality stops holding (the breaking run catches exactly that edit).
    function testCashierIsBoundIntoTermsHash() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this);
        q.salt = keccak256("cashier-order");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));
        vm.deal(address(this), AMOUNT);
        address created = freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
        NinseiEscrow escrow = NinseiEscrow(payable(created));
        require(escrow.cashier() == freshFactory.cashier(), "the quote's cashier must be stored");

        bytes32 expected = keccak256(
            abi.encode(
                q.locker,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                created,
                block.chainid,
                registry,
                freshFactory.cashier(),
                uint16(0),
                uint256(0),
                FEE_TO,
                uint256(0),
                XMR_AMOUNT
            )
        );
        require(escrow.termsHash() == expected, "cashier must be inside termsHash");
    }

    function testDifferentPointsGiveDifferentTerms() public {
        NinseiEscrowFactory freshFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.cashier = freshFactory.cashier();
        q.locker = address(this);
        q.salt = keccak256("order-4");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(freshFactory));
        vm.deal(address(this), AMOUNT * 2);
        address first = freshFactory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
        OrderQuote.Quote memory q2 = buyQuote(AMOUNT, 0, FEE_TO);
        q2.cashier = freshFactory.cashier();
        q2.locker = address(this);
        q2.salt = keccak256("order-5");
        q2.edPointLocker = keccak256("other-point");
        (bytes32 r2, bytes32 s2, uint8 v2) = signFor(q2, address(freshFactory));
        address other = freshFactory.createOrderAndFund{value: AMOUNT}(q2, r2, s2, v2);
        require(first != other, "different points must give different addresses");
        require(
            NinseiEscrow(payable(first)).termsHash() != NinseiEscrow(payable(other)).termsHash(),
            "different points must give different terms"
        );
    }

    /// @dev THE REVERSE DIRECTION (XMR -> ETH): the PROVIDER funds the escrow and the USER takes it.
    /// The contract needs no change for this - it has ROLES, not a direction. The fee is paid by the user
    /// BY DEDUCTION FROM THE PAYOUT (see testSellFeeIsDeductedFromPayoutAndCredited).
    function testReverseRolesProviderFundsUserClaims() public {
        NinseiEscrow escrow = fundedSell(0, FEE_TO);
        require(escrow.locker() == providerAddr(), "the provider must be the locker");
        require(escrow.claimer() == USER, "the user must be the claimer");

        vm.warp(READY_BY - 100);
        bool earlyClaim;
        vm.prank(USER);
        try escrow.claim(HALF_CLAIMER) {
            earlyClaim = false;
        } catch {
            earlyClaim = true;
        }
        require(earlyClaim, "claim must wait for ready");

        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        vm.prank(USER);
        escrow.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT, "the user must be paid");
        require(
            escrow.revealedHalf() == HALF_CLAIMER && escrow.revealedByClaimer(), "the claimer half must be published"
        );
    }

    function testReverseRolesRefundPublishesProviderHalf() public {
        NinseiEscrow escrow = fundedSell(0, FEE_TO);
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(providerAddr().balance == AMOUNT, "the provider must get the ETH back");
        require(
            escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(), "the provider's half must be published"
        );
    }

    // =====================================================================================
    // 15) #122: THE CASHIER FROM THE CONDITIONS - FOREIGN CODE MUST NOT BREAK THE CLAIM
    // =====================================================================================

    /// @dev Removing the codehash check in the constructor reddens THIS test: a twin cashier (the same `depositFor`,
    /// a different code) would be accepted into the order, and its revert would break `claim` - with the claimer's half in the calldata.
    function testCashierWithForeignCodeIsRejectedAtCreation() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.cashier = address(new RevertingCashier()); // the same method, a foreign code
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        vm.deal(address(this), need);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), need);
        require(fails, "a cashier whose code is not the canonical vault must be rejected at creation");
    }

    /// @dev The same refusal for an address WITHOUT CODE: an EOA's code hash is not the cashier's code hash.
    function testCashierWithoutCodeIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.cashier = STRANGER; // an address without code
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        vm.deal(address(this), need);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), need);
        require(fails, "a cashier without code must be rejected");
    }

    /// @dev THE CONTROL AND THE MAIN CONSEQUENCE: the canonical cashier is accepted, and a `claim` with a non-zero
    /// fee goes through, with the fee CREDITED. A foreign cashier can no longer be in an order at all - a foreign code's
    /// refusal obstructs neither the claim nor the reveal of the half.
    function testCanonicalVaultIsAcceptedAndClaimCreditsIt() public {
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        uint256 pushBefore = FEE_TO.balance;
        vm.warp(MID); // claim window: a claim is valid even without the mark (#88)
        escrow.claim(HALF_CLAIMER);
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claim must reveal the half");
        require(vault.balanceOf(FEE_TO) == fee, "the canonical vault must be credited with the fee");
        require(FEE_TO.balance == pushBefore, "the fee must be credited, not pushed");
    }

    /// @dev #53 ITEM 1: A SECOND CANONICAL-CODE VAULT IS STILL THE WRONG VAULT. The attack was a contract with
    /// the canonical runtime and crafted storage: its code hash matched, so `initialize` accepted it, and its
    /// overflowing `depositFor` reverted every claim after the payout. Address equality with the factory's own
    /// vault closes that branch; this test proves the quote's cashier is not free to be another vault.
    function testAnotherCanonicalVaultIsRejected() public {
        NinseiFeeVault otherVault = new NinseiFeeVault();
        // THE ATTACK SHAPE: canonical runtime code, crafted storage. The old check compared only the code hash, so
        // this vault passed and its overflowing `depositFor` reverted every claim after the payout.
        vm.store(address(otherVault), keccak256(abi.encode(FEE_TO, uint256(0))), bytes32(type(uint256).max));
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.cashier = address(otherVault);
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        vm.deal(address(this), need);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), need);
        require(fails, "a vault that is not the factory's cashier must be rejected");
    }

    /// @dev #53 ITEM 2: v = 0 IS NOT AN ALIAS. The raw `sigV` is part of the clone init code, so accepting 0/1
    /// as well as 27/28 would let one signed quote create two escrows at two addresses.
    function testRawSigVIsNotASecondEscrow() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        require(v == 27 || v == 28, "vm.sign returns a canonical v");
        require(
            OrderQuote.recover(q, address(factory), block.chainid, r, s, v) == providerAddr(),
            "the canonical v must recover"
        );
        require(
            OrderQuote.recover(q, address(factory), block.chainid, r, s, v - 27) == address(0),
            "a raw recovery id must not recover the same quote"
        );
    }

    /// @dev #53 ITEM 3: A COMMITMENT WHOSE LOW 160 BITS ARE ZERO OPENS WITH THE HALF 0. `halfMatchesCommit`
    /// compares exactly those bits with ecrecover(0, ...), which is the zero address for half 0.
    function testZeroLowBitsCommitmentIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.commitHalfClaimer = bytes32(uint256(1) << 160); // low 160 bits are zero
        vm.deal(address(this), AMOUNT);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a commitment with zero low bits must be rejected for the claimer");

        OrderQuote.Quote memory q2 = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT);
        bool failsLocker = !tryCreate(q2, bytes32(uint256(1) << 160), AMOUNT);
        require(failsLocker, "a commitment with zero low bits must be rejected for the locker");
    }

    /// @dev #53 ITEM 4: AN ORDER CANNOT BE BORN INSIDE ITS CLAIM WINDOW. Without this guard it would be
    /// claimable at once without a ready mark.
    function testOrderCannotBeBornAfterReadyBy() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.readyBy = uint64(block.timestamp);
        q.t1 = q.readyBy + 1;
        vm.deal(address(this), AMOUNT);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "an order created after readyBy must be refused");
    }

    /// @dev #53 ITEM 5: a second `markReady` names the state instead of reusing `AlreadyClosed`.
    function testSecondMarkReadyIsAlreadyReady() public {
        NinseiEscrow escrow = fundedBuy(0, FEE_TO);
        vm.prank(LOCKER);
        escrow.markReady();
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrow.AlreadyReady.selector);
        escrow.markReady();
    }

    // =====================================================================================
    // 16) #123: A COMMITMENT-POINT - A GARBAGE HALF NO LONGER OPENS THE ESCROW
    // =====================================================================================

    /// @dev THE MAIN TEST OF #123. The ETH depositor commits to `keccak256(GARBAGE)` and a GENUINE point.
    /// The OLD contract (checks `keccak256(half) == commit`) would have accepted a refund with the garbage half, returned
    /// the ETH and locked the counterparty's XMR. The new one checks the POINT with the `ecrecover` trick - garbage has none.
    /// Returning the check to the old formula reddens THIS test: the refund would go through.
    function testJunkHalfThatMatchedTheOldKeccakCommitDoesNotRefund() public {
        bytes32 junk = bytes32(uint256(0xdeadbeef));
        bytes32 oldStyle = keccak256(abi.encodePacked(junk)); // exactly what the OLD contract would have accepted
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, oldStyle, AMOUNT); // creation does not check the link - that was the hole
        bool fails;
        try escrow.refund(junk) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a half that only matched the old keccak commitment must not open the escrow");
        (bool funded, bool claimed, bool refunded,) = escrow.status();
        require(funded && !claimed && !refunded, "the escrow must stay open: no refund happened");
    }

    /// @dev THE CLAIM MIRROR: the claimer's garbage half (in the old style) does not take the ETH.
    function testJunkClaimerHalfThatMatchedTheOldKeccakCommitDoesNotClaim() public {
        bytes32 junk = bytes32(uint256(0xfeed));
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.commitHalfClaimer = keccak256(abi.encodePacked(junk)); // the old commitment style
        vm.deal(address(this), AMOUNT);
        NinseiEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.warp(MID);
        bool fails;
        try escrow.claim(junk) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a junk claimer half must not claim");
    }

    /// @dev CONTROL: an honest half (whose point gives the commitment) opens the refund and is published.
    function testCommittedPointHalfRefunds() public {
        NinseiEscrow escrow = fundedBuy(0, FEE_TO);
        escrow.refund(HALF_LOCKER);
        require(
            escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(),
            "the committed half must refund and be published"
        );
    }

    /// @dev THE OTHER SIDE'S half does not answer the commitment-point - a refusal (the same `BadHalf` branch).
    function testHalfOfTheOtherSideIsRejected() public {
        NinseiEscrow escrow = fundedBuy(0, FEE_TO);
        bool fails;
        try escrow.refund(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "the other side's half must not refund");
    }

    // =====================================================================================
    // 17) ISSUE #114: ONE IMPLEMENTATION, ONE CLONE PER ORDER, CONDITIONS IN THE CLONE'S CODE
    // =====================================================================================

    /// @dev THE TWO CLONES ARE TWO CONTRACTS (the isolation test of the closed PR #117, carried over to the
    /// #114 shape): the CODE is shared, the STORAGE and the MONEY are not. Closing one order must not move a
    /// single wei of the other.
    function testClonesKeepSeparateMoneyAndState() public {
        OrderQuote.Quote memory a = buyQuote(AMOUNT, 0, FEE_TO); // the depositor is LOCKER
        a.salt = keccak256("iso-A");
        (bytes32 ar, bytes32 as_, uint8 av) = signFor(a, address(factory));
        OrderQuote.Quote memory b = buyQuote(2 * AMOUNT, 0, FEE_TO);
        b.salt = keccak256("iso-B");
        (bytes32 br, bytes32 bs, uint8 bv) = signFor(b, address(factory));
        vm.deal(LOCKER, 3 * AMOUNT);
        vm.prank(LOCKER);
        NinseiEscrow ea = NinseiEscrow(payable(factory.createOrderAndFund{value: AMOUNT}(a, ar, as_, av)));
        vm.prank(LOCKER);
        NinseiEscrow eb = NinseiEscrow(payable(factory.createOrderAndFund{value: 2 * AMOUNT}(b, br, bs, bv)));
        require(address(ea) != address(eb), "two orders must live at two addresses");
        require(ea.amount() == AMOUNT && eb.amount() == 2 * AMOUNT, "each clone must carry its own terms");

        // CLOSE THE FIRST ORDER: nothing of the second must move.
        vm.warp(T1);
        ea.refund(HALF_LOCKER);
        require(address(ea).balance == 0, "the closed order must be empty");
        (bool fundedB, bool claimedB, bool refundedB, uint256 bb) = eb.status();
        require(fundedB && !claimedB && !refundedB && bb == 2 * AMOUNT, "the other order's money must be untouched");
        require(eb.amount() == 2 * AMOUNT && eb.locker() == LOCKER, "the other order's state must be untouched");
    }

    /// @dev CORRECTION 1 (issue #114): A DIRECT CALL TO THE IMPLEMENTATION MUST BE REFUSED. The implementation
    /// reads its conditions from the code of the contract it runs in; called directly, it would read its own
    /// runtime tail. Every entry point - money paths and getters alike - refuses with DirectCall.
    function testImplementationItselfRefusesDirectCalls() public {
        NinseiEscrow impl = NinseiEscrow(payable(factory.implementation()));
        require(address(impl).code.length > 0, "the factory must have deployed an implementation");

        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        r; // the quote is only here to make the attempt realistic
        s;
        v;
        vm.deal(address(this), AMOUNT);

        bool fails;
        try impl.initialize{value: AMOUNT}() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "the implementation must not be initializable directly");
        try impl.markReady() {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "markReady on the implementation must be refused");
        try impl.claim(HALF_CLAIMER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "claim on the implementation must be refused");
        try impl.refund(HALF_LOCKER) {
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "refund on the implementation must be refused");
        try impl.locker() returns (address payable got) {
            got;
            fails = false;
        } catch {
            fails = true;
        }
        require(fails, "a getter on the implementation must be refused, not answered with the bytecode tail");
    }

    /// @dev CORRECTION 2 (issue #114): A FACTORY WHOSE IMPLEMENTATION HAS NO CODE MUST REFUSE TO CREATE AN ORDER.
    /// A DELEGATECALL to a code-less address SUCCEEDS, so such a clone would take ETH and its claim/refund would
    /// "pass" while doing nothing. The factory is pointed at a codeless address and must stop before deploying.
    function testFactoryRefusesToCloneWithoutImplementationCode() public {
        vm.store(address(factory), bytes32(uint256(0)), bytes32(uint256(uint160(address(STRANGER)))));
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("no-code-impl");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        vm.expectRevert(NinseiEscrowFactory.ImplementationHasNoCode.selector);
        factory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
    }

    /// @dev CORRECTION 2, THE HASH: a factory pointed at a DIFFERENT contract (code present, wrong hash) must
    /// also refuse. This is exactly the check a client repeats on chain.
    function testFactoryRefusesForeignImplementationCode() public {
        vm.store(address(factory), bytes32(uint256(0)), bytes32(uint256(uint160(address(vault)))));
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("foreign-impl");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        vm.expectRevert(NinseiEscrowFactory.ImplementationCodeMismatch.selector);
        factory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
    }

    /// @dev CORRECTION 2, THE CLIENT'S VIEW: the pair the factory checks is public and self-consistent, and the
    /// implementation has NO immutable fields, so its code hash is the SAME protocol constant on every network -
    /// a client can check it exactly as the factory does.
    function testImplementationAddressAndCodeHashAreCheckableByAClient() public view {
        address impl = factory.implementation();
        bytes32 recorded = factory.implementationCodeHash();
        require(impl.code.length > 0, "the client finds the implementation through the factory");
        require(impl.codehash == recorded, "the live code hash must equal the recorded one (what the factory checks)");
        require(recorded == keccak256(type(NinseiEscrow).runtimeCode), "the recorded hash must be the canonical one");
    }

    /// @dev THE CLONE IS AN EIP-1167 PROXY WITH THE CONDITIONS IN ITS CODE. 45 bytes of proxy + 26 words of
    /// conditions = 877 bytes; the locker word sits right after the proxy. This pins the layout the reader uses.
    function testCloneIsAProxyWithConditionsInItsCode() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("shape");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        address clone = factory.createOrderAndFund{value: AMOUNT}(q, r, s, v);
        bytes memory code = clone.code;
        require(code.length == 877, "a clone must be 45 proxy bytes plus 26 condition words");
        require(
            code[0] == 0x36 && code[1] == 0x3d && code[2] == 0x3d && code[3] == 0x37 && code[4] == 0x3d
                && code[5] == 0x3d && code[6] == 0x3d && code[7] == 0x36 && code[8] == 0x3d && code[9] == 0x73,
            "the clone must start with the EIP-1167 prologue"
        );
        bytes32 lockerWord;
        assembly ("memory-safe") {
            lockerWord := mload(add(code, add(0x20, add(45, mul(4, 0x20)))))
        }
        require(address(uint160(uint256(lockerWord))) == address(this), "the conditions must live in the clone's code");
    }

    /// @dev A CONTRACT THAT DELEGATES TO THE CANONICAL IMPLEMENTATION BUT HAS A NON-CANONICAL 877-BYTE CODE
    /// SHAPE MUST BE REFUSED. The raw EVM payload copies calldata, delegatecalls the implementation and bubbles
    /// the answer; the length is 877, so a length-only guard would accept it and serve arbitrary terms.
    function testCloneShapeRejectsNonCanonicalDelegatecaller() public {
        address target = address(0xC0DE02);
        bytes memory code = new bytes(877);
        code[0] = 0x36;
        code[1] = 0x3d;
        code[2] = 0x3d;
        code[3] = 0x37;
        code[4] = 0x3d;
        code[5] = 0x3d;
        code[6] = 0x36;
        code[7] = 0x3d;
        code[8] = 0x73;
        bytes20 implBytes = bytes20(factory.implementation());
        for (uint256 i = 0; i < 20; i++) {
            code[9 + i] = implBytes[i];
        }
        code[29] = 0x5a;
        code[30] = 0xf4;
        code[31] = 0x3d;
        code[32] = 0x3d;
        code[33] = 0x3d;
        code[34] = 0x37;
        code[35] = 0x3d;
        code[36] = 0x3d;
        code[37] = 0xfd;
        vm.etch(target, code);
        bool failed;
        try NinseiEscrow(payable(target)).initialize() {
            failed = false;
        } catch {
            failed = true;
        }
        require(failed, "a non-canonical delegatecaller must be refused");
    }

    /// @dev A CLONE PRE-FUNDED AT ITS PREDICTED ADDRESS KEEPS THE SURPLUS OUT OF THE CLAIM PAYOUT; only the
    /// ordinary deposit moves on claim, and the surplus goes to the locker through rescue after close.
    function testPreFundedCloneSurplusIsRescuedToLocker() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = LOCKER;
        q.salt = keccak256("pre-funded-order");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        address predicted = factory.predict(q, r, s, v);
        vm.deal(predicted, EXTRA);
        NinseiEscrow escrow = createSigned(q, r, s, v, AMOUNT);
        require(address(escrow) == predicted, "the pre-funded prediction must be the born clone");
        require(address(escrow).balance == AMOUNT + EXTRA, "the clone must hold deposit plus surplus");

        vm.warp(MID);
        uint256 providerBefore = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == providerBefore + AMOUNT, "claim must pay only the signed amount");
        require(address(escrow).balance == EXTRA, "the surplus must stay in the escrow after claim");

        uint256 lockerBefore = LOCKER.balance;
        vm.prank(STRANGER);
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBefore + EXTRA, "surplus must go to the locker");
        require(address(escrow).balance == 0, "the closed escrow must be empty after rescue");
    }

    /// @dev THE SALT NAMESPACE IS PER LOCKER. Two different lockers may use the same salt; each has its own
    /// order in its namespace. The legacy global lookup keeps reporting the first funded order, never zero, so a
    /// second order cannot hide it from recovery.
    function testSaltNamespaceIsPerLocker() public {
        bytes32 sharedSalt = keccak256("shared-salt");
        OrderQuote.Quote memory q1 = buyQuote(AMOUNT, 0, FEE_TO);
        q1.locker = LOCKER;
        q1.salt = sharedSalt;
        (bytes32 r1, bytes32 s1, uint8 v1) = signFor(q1, address(factory));
        NinseiEscrow first = createSigned(q1, r1, s1, v1, AMOUNT);

        OrderQuote.Quote memory q2 = buyQuote(AMOUNT, 0, FEE_TO);
        q2.locker = USER;
        q2.salt = sharedSalt;
        (bytes32 r2, bytes32 s2, uint8 v2) = signFor(q2, address(factory));
        NinseiEscrow second = createSigned(q2, r2, s2, v2, AMOUNT);

        require(address(first) != address(second), "different lockers must get different escrows");
        require(factory.escrowBySaltFor(LOCKER, sharedSalt) == address(first), "first locker namespace");
        require(factory.escrowBySaltFor(USER, sharedSalt) == address(second), "second locker namespace");
        require(factory.escrowBySalt(sharedSalt) == address(first), "legacy lookup must keep the first order");
        require(first.locker() == LOCKER && second.locker() == USER, "each clone must read its own locker");
    }

    /// @dev XMR AMOUNT IS READABLE, PART OF termsHash, AND ZERO IS REFUSED AT BIRTH.
    function testXmrAmountGetterTermsHashAndZeroRefusal() public {
        NinseiEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        require(escrow.xmrAmount() == XMR_AMOUNT, "xmrAmount getter must return the signed amount");
        require(escrow.salt() != bytes32(0), "salt getter must return the signed salt");
        bytes32 withoutXmr = keccak256(
            abi.encode(
                LOCKER,
                providerAddr(),
                commitOf(HALF_LOCKER),
                commitOf(HALF_CLAIMER),
                PT_LOCKER,
                PT_CLAIMER,
                PT_VIEW_LOCKER,
                AMOUNT,
                READY_BY,
                T1,
                address(escrow),
                block.chainid,
                registry,
                address(vault),
                uint16(FEE_BPS),
                AMOUNT * FEE_BPS / 10000,
                FEE_TO,
                uint256(0)
            )
        );
        require(escrow.termsHash() != withoutXmr, "xmrAmount must be inside termsHash");

        OrderQuote.Quote memory zero = buyQuote(AMOUNT, 0, FEE_TO);
        zero.xmrAmount = 0;
        require(!tryCreate(zero, commitOf(HALF_LOCKER), AMOUNT), "zero xmrAmount must be refused at birth");
    }

    /// @dev DEAD FEE RECIPIENTS ARE REFUSED AT BIRTH: the escrow itself and the fee vault cannot ever call
    /// withdraw, so a fee credited there would be locked forever.
    function testEscrowRejectsDeadFeeRecipients() public {
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        OrderQuote.Quote memory toVault = buyQuote(AMOUNT, FEE_BPS, address(vault));
        require(!tryCreate(toVault, commitOf(HALF_LOCKER), need), "the vault cannot be a fee recipient");
        OrderQuote.Quote memory toFactory = buyQuote(AMOUNT, FEE_BPS, address(factory));
        require(!tryCreate(toFactory, commitOf(HALF_LOCKER), need), "the factory cannot be a fee recipient");
    }

    /// @dev THE VAULT REFUSES ITSELF AS RECIPIENT AND A ZERO WITHDRAWAL TARGET.
    function testVaultRejectsSelfRecipientAndZeroWithdrawTarget() public {
        vm.deal(address(this), 1 ether);
        vm.expectRevert(NinseiFeeVault.BadRecipient.selector);
        vault.depositFor{value: 1 ether}(address(vault));

        vm.prank(FEE_TO);
        vm.expectRevert(NinseiFeeVault.ZeroRecipient.selector);
        vault.withdrawTo(payable(address(0)));
        vm.prank(FEE_TO);
        vm.expectRevert(NinseiFeeVault.BadRecipient.selector);
        vault.withdrawTo(payable(address(vault)));
    }

    /// @dev A RECIPIENT THAT CANNOT RECEIVE ETH CAN STILL RECOVER ITS CREDIT BY NAMING A PAYABLE DESTINATION.
    function testWithdrawToRecoversForNonReceivingRecipient() public {
        NonReceivingFeeRecipient recipient = new NonReceivingFeeRecipient(vault);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        NinseiEscrow escrow = fundedBuy(FEE_BPS, address(recipient));
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(vault.balanceOf(address(recipient)) == fee, "the fee must be credited to the non-receiving address");

        vm.expectRevert(NinseiFeeVault.TransferFailed.selector);
        recipient.withdraw();
        require(vault.balanceOf(address(recipient)) == fee, "a failed withdrawal must leave the credit intact");

        address payable destination = payable(address(0xD357));
        uint256 before = destination.balance;
        recipient.withdrawTo(destination);
        require(destination.balance == before + fee, "withdrawTo must deliver the credit to the chosen address");
        require(vault.balanceOf(address(recipient)) == 0, "withdrawTo must zero the credit");
        require(address(vault).balance == 0, "the vault must be empty");
    }

    /// @dev DIRECT DEPOSITS AND FORCED ETH DO NOT TOUCH PER-RECIPIENT CREDITS; the vault stays at least solvent.
    function testVaultDirectDepositAndForcedEthDoNotTouchCredits() public {
        vm.deal(address(this), 0.5 ether);
        vault.depositFor{value: 0.5 ether}(FEE_TO);
        require(vault.balanceOf(FEE_TO) == 0.5 ether, "a direct deposit credits its recipient");
        vm.deal(address(vault), address(vault).balance + 1 ether);
        require(vault.balanceOf(FEE_TO) == 0.5 ether, "forced ETH must not change credits");
        require(address(vault).balance == 1.5 ether, "forced ETH stays in the vault");
        vm.prank(FEE_TO);
        vault.withdraw();
        require(FEE_TO.balance == 0.5 ether, "the recipient withdraws only its own credit");
        require(address(vault).balance == 1 ether, "forced ETH remains unwithdrawable");
    }

    /// @dev A MID-CLAIM RESCUE DRAINS THE FEE, SO THE FEE CREDIT FAILS AND THE WHOLE CLAIM REVERTS; the order
    /// remains open and keeps the deposit plus surplus.
    function testMidClaimRescueRevertsTheWholeClaim() public {
        ReentrantRescuer claimer = new ReentrantRescuer();
        OrderQuote.Quote memory q = mkQuote(
            providerAddr(), providerAddr(), providerAddr(), address(claimer), AMOUNT, FEE_BPS, FEE_TO, VALID_UNTIL, 3
        );
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        NinseiEscrow escrow = createSigned(q, r, s, v, AMOUNT);
        claimer.setEscrow(escrow);
        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        vm.deal(address(escrow), address(escrow).balance + EXTRA);
        uint256 held = address(escrow).balance;

        vm.prank(STRANGER);
        bool failed;
        try escrow.claim(HALF_CLAIMER) {
            failed = false;
        } catch {
            failed = true;
        }
        require(failed, "the mid-claim rescue must make the fee credit fail and revert the claim");
        require(!escrow.claimed(), "a reverted claim must leave the order open");
        require(address(escrow).balance == held, "a reverted claim must keep the whole balance");
    }

    /// @dev A QUOTE NAMING A KEY REVOKED BEFORE BIRTH IS REFUSED, AND A QUOTE FOR ONE FACTORY CANNOT BE BORN AT
    /// ANOTHER. Both checks meet at the real registry and the real factory, not a fixed unit vector.
    function testRegistryRevocationBeforeBirthAndCrossFactoryRefusal() public {
        NinseiMakerRegistry makerRegistry = new NinseiMakerRegistry();
        address provider = providerAddr();
        vm.prank(provider);
        makerRegistry.set("https://maker.example", keccak256("meta"), 1, address(factory));

        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.registry = address(makerRegistry);
        q.locker = LOCKER;
        q.salt = keccak256("revoked-before-birth");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.prank(provider);
        makerRegistry.remove();

        vm.deal(LOCKER, AMOUNT);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrow.WrongProvider.selector);
        factory.createOrderAndFund{value: AMOUNT}(q, r, s, v);

        // A quote signed for one factory must not be accepted by another factory (same chain, other domain).
        NinseiEscrowFactory otherFactory = new NinseiEscrowFactory();
        OrderQuote.Quote memory cross = buyQuote(AMOUNT, 0, FEE_TO);
        cross.cashier = otherFactory.cashier();
        cross.locker = LOCKER;
        cross.salt = keccak256("cross-factory");
        cross.registry = registry;
        (bytes32 cr, bytes32 cs, uint8 cv) = signFor(cross, address(factory));
        vm.deal(LOCKER, AMOUNT);
        vm.prank(LOCKER);
        vm.expectRevert(NinseiEscrow.BadSignature.selector);
        otherFactory.createOrderAndFund{value: AMOUNT}(cross, cr, cs, cv);
    }

    // =====================================================================================
    // 18) GAS (issue #114): creation, markReady and claim of a single order, side by side
    // =====================================================================================

    event GasMeasured(string name, uint256 gasUsed);

    // Ceilings keep a gas regression visible. They leave headroom over the pinned compiler's measurement while
    // turning each benchmark into a test with a pass/fail requirement.
    uint256 private constant MAX_CREATE_GAS = 500_000;
    uint256 private constant MAX_MARK_READY_GAS = 50_000;
    uint256 private constant MAX_CLAIM_GAS = 150_000;

    /// @dev GAS OF EXACTLY ONE ORDER: one `createOrderAndFund` per test, so the gas-report row for that function
    /// is one call, not an average over differently-shaped cases.
    function testGasSingleOrderCreation() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("gas-single");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        uint256 g0 = gasleft();
        NinseiEscrow escrow = NinseiEscrow(payable(factory.createOrderAndFund{value: AMOUNT}(q, r, s, v)));
        uint256 used = g0 - gasleft();
        require(used > 0 && used <= MAX_CREATE_GAS, "single order creation exceeded its gas ceiling");
        (bool funded,,,) = escrow.status();
        require(funded, "the measured creation must fund the order");
    }

    /// @dev THE THREE NUMBERS THE ISSUE ASKS TO COMPARE: createOrderAndFund, markReady, claim - one order, one call each.
    function testGasBreakdown() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("gas-breakdown");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);

        uint256 g0 = gasleft();
        NinseiEscrow escrow = NinseiEscrow(payable(factory.createOrderAndFund{value: AMOUNT}(q, r, s, v)));
        uint256 used = g0 - gasleft();
        emit GasMeasured("createOrderAndFund", used);
        require(used > 0 && used <= MAX_CREATE_GAS, "createOrderAndFund exceeded its gas ceiling");

        g0 = gasleft();
        escrow.markReady();
        used = g0 - gasleft();
        emit GasMeasured("markReady", used);
        require(used > 0 && used <= MAX_MARK_READY_GAS, "markReady exceeded its gas ceiling");
        require(escrow.ready(), "the measured markReady must mark the order");

        vm.warp(MID);
        g0 = gasleft();
        escrow.claim(HALF_CLAIMER);
        used = g0 - gasleft();
        emit GasMeasured("claim", used);
        require(used > 0 && used <= MAX_CLAIM_GAS, "claim exceeded its gas ceiling");
        require(escrow.claimed(), "the measured claim must close the order");
    }
}
