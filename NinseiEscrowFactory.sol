// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {NinseiEscrow} from "./NinseiEscrow.sol";
import {NinseiFeeVault} from "./NinseiFeeVault.sol";
import {OrderQuote} from "./OrderQuote.sol";

/// @dev What the factory needs from a Uniswap v3 SwapRouter02 to turn a token into its wrapped native.
interface ISwapRouter02 {
    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params) external payable returns (uint256 amountIn);
}

/// @dev What the factory needs from the wrapped native token.
interface IWETH9 {
    function withdraw(uint256 wad) external;
}

/// @title NinseiEscrowFactory - creation of one order's escrow
/// @notice There is no order registry here and there will not be: the list is rebuilt from events, so a client needs
/// neither our database nor access to our services - only the factory address and its deployment block.
/// @dev THE FACTORY HAS NO FEE SETTINGS. The rate and the recipient are part of the SIGNED order conditions
/// (decision #76) and the escrow takes them from there. The rate cap - the only constant - is held by the escrow.
/// The maker registry is likewise an ORDER parameter (decision 13) that the factory does not know.
/// @dev THE FACTORY DOES NOT MINT A CASHIER PER ORDER. It deploys ONE NinseiFeeVault in its constructor and names
/// it in `cashier()`. A quote must name that exact address; an escrow refuses any other vault, even one with the
/// same runtime code and crafted storage (#53 item 1).
/// @dev SINCE ISSUE #114 EVERY ORDER IS A CLONE. The factory deploys ONE implementation of NinseiEscrow in its
/// constructor and then, per order, an EIP-1167 minimal proxy of it (CREATE2). The conditions (the signed quote,
/// which carries the depositor's three fields, and the signature) are appended to the clone's RUNTIME CODE, so the escrow reads
/// them back without a single storage write at birth - and the clone's address still is a function of those
/// conditions (they are part of the init code), so `predict` and "the address is the conditions" both hold.
/// @dev THE IMPLEMENTATION ADDRESS LIVES IN STORAGE RATHER THAN `immutable`, AND THAT IS DELIBERATE. An
/// `immutable` would be baked into the factory's own deployed code; every factory deployed by a different
/// account would then get a different implementation (its own constructor deploys one), so two factories of
/// the SAME build would carry two different `extcodehash` values - and the interface policy "one code, one
/// hash" (a provider may run their own factory of the same code; the client checks the code) would break.
/// In storage the address does not touch the factory's code, so the code is one value for all deployments.
// The factory keeps no ETH: the native entry forwards msg.value to the clone in the same call; the token-funded
// entry receives native coin only from the wrapped native during its own unwrap and forwards the exact deposit in
// that same call. A withdraw function would create a path for money it never holds.
// aderyn-fp-next-line(contract-locks-ether)
contract NinseiEscrowFactory {
    /// @notice The order has been created. All fields, so a side can check the order against the chain, not against chat.
    event OrderCreated(
        address indexed escrow,
        address indexed locker,
        address indexed claimer,
        bytes32 commitHalfLocker,
        bytes32 commitHalfClaimer,
        bytes32 edPointLocker,
        bytes32 edPointClaimer,
        bytes32 edViewPointLocker,
        uint256 amount,
        uint256 xmrAmount,
        uint64 readyBy,
        uint64 t1,
        bytes32 salt,
        address registry,
        address provider,
        address quoteKey
    );

    error NothingToFund();
    /// @notice Only the locker named in the quote may deposit: otherwise one party would send the money while the
    /// `locker` role (the right to refund, the right to mark readiness) went to another.
    error NotLocker();
    /// @notice The clone init code outgrew the two-byte length prefix. A conditions set this large would not fit the
    /// runtime prologue at all, and truncating the length would deploy a clone whose tail is cut.
    error InitCodeTooLarge();
    /// @notice CREATE2 returned the zero address: the init code is unusable.
    error CloneFailed();
    /// @notice A funded order already exists for this (locker, salt) namespace. One salt identifies at most one
    /// order per locker; another locker's namespace is separate.
    error SaltAlreadyUsed(bytes32 salt, address escrow);
    /// @notice THE IMPLEMENTATION HAS NO CODE (issue #114, correction 2). A DELEGATECALL to an address without
    /// code SUCCEEDS and returns nothing, so a clone created before its implementation would accept ETH and its
    /// `markReady`/`claim`/`refund` would appear to go through while doing NOTHING. The factory must never create
    /// such a clone, so it checks the code is present before every creation.
    error ImplementationHasNoCode();
    /// @notice THE IMPLEMENTATION'S CODE IS NOT THE EXPECTED ONE (issue #114, correction 2). The hash recorded at
    /// deployment must equal the live `codehash` of the implementation: otherwise the clones would execute
    /// foreign logic. The client checks the same pair (`implementation`, `implementationCodeHash`) on chain.
    error ImplementationCodeMismatch();
    /// @notice The token-funded entry only pays the provider's side of a buy. A sale deposits native coin,
    /// which is already the asset the escrow holds, and a malformed direction is refused before any token moves.
    error TokenFundingOnlyBuy();
    /// @notice The token-funded entry takes no native coin: value for the escrow is produced only by the swap.
    error NativeNotAccepted();
    /// @notice A token callback tried to enter the token-funded entry again while its balances are open.
    error TokenFundingReentrant();
    /// @notice The token, wrapped native or router was empty or named the same address twice.
    error TokenNotSupported();
    /// @notice The router address carries no code.
    error RouterHasNoCode();
    /// @notice The wrapped native address carries no code.
    error WethHasNoCode();
    /// @notice A zero input cap would allow the swap to take nothing and cannot pay the order.
    error MaxTokenInZero();
    /// @notice The token refused `transfer` or `transferFrom`, returned false, or returned a malformed answer.
    error TokenTransferFailed();
    /// @notice The token refused `approve`, returned false, or returned a malformed answer.
    error TokenApprovalFailed();
    /// @notice The EIP-2612 `permit` call failed: the signature, deadline or token support was refused.
    error TokenPermitFailed();
    /// @notice The token taken in did not equal the approved input cap, so the factory cannot account for it.
    error TokenBalanceMismatch();
    /// @notice The token balances around the swap or the refund did not return to their starting point.
    error TokenAccounting();
    /// @notice Unwrapping the wrapped native failed.
    error WethWithdrawFailed();
    /// @notice The native balance changed by any amount other than the exact escrow deposit.
    error UnexpectedEth();
    /// @notice The factory accepts native coin only from the wrapped native during an unwrap.
    error EthNotWeth();

    /// @notice The shared implementation every order's clone delegatecalls. Deployed once, here, in the constructor.
    address public implementation;
    /// @notice `keccak256(type(NinseiEscrow).runtimeCode)`: the canonical hash the implementation's live `codehash`
    /// must equal. Recorded at deployment so the factory can re-check it on every creation, and read by clients
    /// so they check exactly what the factory checks.
    bytes32 public implementationCodeHash;
    /// @notice The one fee vault this factory names. Deployed here, in the constructor, so no caller can choose a
    /// look-alike vault for an order. It is readable by clients and is the only cashier an escrow of this factory
    /// accepts.
    address public cashier;
    /// @notice The escrow funded for a salt, once per locker namespace. Zero means the salt is free for that
    /// locker. Kept for callers that only need the per-locker key.
    mapping(address => mapping(bytes32 => address)) private _escrowBySaltFor;
    /// @notice Legacy global salt lookup: the first escrow written for a salt. Kept for compatibility. A second
    /// locker using the same salt does not overwrite or hide it; new callers can use `escrowBySaltFor`.
    mapping(bytes32 => address) private _escrowBySalt;
    /// @notice Guards the token-funded entry against a callback re-entering it while its token and native
    /// balances are open. The native entry creates the escrow immediately and shares no temporary balance.
    bool private _tokenFundingActive;
    /// @notice The wrapped native allowed to send native coin during its own unwrap in the token-funded entry.
    address private _activeWeth;

    /// @notice The parameters of the token-to-native leg. The router and the wrapped native are supplied by the
    /// caller for the chain at hand; the factory has never carried network-specific constants.
    struct TokenFunding {
        address token;
        address weth;
        address router;
        uint24 fee;
        uint256 maxTokenIn;
        uint160 sqrtPriceLimitX96;
    }

    /// @notice An EIP-2612 permit signed by the caller for the factory to spend `maxTokenIn` of the token.
    struct TokenPermit {
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @dev THE IMPLEMENTATION AND THE CASHIER ARE BORN HERE, ONCE PER FACTORY. The factory still takes no arguments:
    /// both its code-derived hash and the implementation's address are part of the code the interface policy checks.
    /// NinseiEscrow has no constructor arguments and NO IMMUTABLE FIELDS, so its runtime code (and therefore its
    /// code hash) is the same on every network: the value stored here is a protocol constant, not a per-deployment one.
    constructor() {
        NinseiEscrow impl = new NinseiEscrow();
        implementation = address(impl);
        implementationCodeHash = keccak256(type(NinseiEscrow).runtimeCode);
        cashier = address(new NinseiFeeVault());
    }

    /// @notice The native balance can arrive only when the wrapped native unwraps the exact deposit during
    /// `createOrderAndFundWithToken`. Every other sender is refused, so the factory still holds no native coin.
    receive() external payable {
        if (_activeWeth == address(0) || msg.sender != _activeWeth) revert EthNotWeth();
    }

    /// @notice The EIP-712 domain separator under which THIS factory's quotes are signed. The answer is public so
    /// that the node and the SDK can check the domain without building it their own way; the escrow computes it with
    /// the same code (`OrderQuote`), taking the factory's `msg.sender` and the live `block.chainid`.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return OrderQuote.domainSeparator(address(this), block.chainid);
    }

    /// @notice The order funded for a salt by one locker, once. This is the per-locker namespace: another
    /// caller's node or quote cannot consume this locker's salt.
    function escrowBySaltFor(address locker, bytes32 salt) external view returns (address) {
        return _escrowBySaltFor[locker][salt];
    }

    /// @notice Legacy global lookup: the first escrow written for a salt, if any. A funded order is never
    /// reported as missing after another locker uses the same salt; that second order is found through
    /// `escrowBySaltFor(locker, salt)`.
    function escrowBySalt(bytes32 salt) external view returns (address) {
        return _escrowBySalt[salt];
    }

    /// @dev THERE ARE NO FUNCTIONS HERE THAT DO NOT MOVE MONEY: along with `fund()` the escrow lost its way to fill an
    /// empty shell, so `createOrder` (without money) is gone - it would create a shell that nothing could fill.
    function createOrderAndFund(OrderQuote.Quote calldata quote, bytes32 sigR, bytes32 sigS, uint8 sigV)
        external
        payable
        returns (address escrow)
    {
        if (msg.value == 0) revert NothingToFund();
        if (quote.locker != msg.sender) revert NotLocker();
        escrow = _create(quote, sigR, sigS, sigV, msg.value);
        _emitOrderCreated(escrow, quote);
    }

    /// @notice Create and fund a buy order with an ERC-20 token in ONE transaction. The caller is the quoted
    /// `locker`; the factory takes at most `maxTokenIn`, swaps exactly `quote.amount + quote.fee` of wrapped
    /// native to itself through the declared Uniswap v3 router, unwraps it to native coin and passes that exact
    /// deposit to the clone. Any token the swap did not use returns to the caller in the same transaction.
    /// @dev The swap uses exact output: the escrow requires exactly `amount + fee`, and there is no surplus native
    /// coin to refund. Token approval to the router is reset to zero after the swap. SwapRouter02's
    /// `exactOutputSingle` carries no deadline; the signed quote's `validUntil`, checked by the clone in this same
    /// transaction, is the effective deadline, and `maxTokenIn` bounds the input.
    function createOrderAndFundWithToken(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        TokenFunding calldata funding
    ) external payable tokenFundingLocked returns (address escrow) {
        TokenPermit memory permit = TokenPermit({deadline: 0, v: 0, r: 0, s: 0});
        return _createOrderAndFundWithToken(quote, sigR, sigS, sigV, funding, false, permit);
    }

    /// @notice The same token-funded buy with an EIP-2612 permit signed by the caller, so a token that supports
    /// `permit` needs no separate approval transaction before this call. The permit authorises the factory to
    /// spend `funding.maxTokenIn`; the permit fails closed with `TokenPermitFailed` and no token moves.
    function createOrderAndFundWithTokenPermit(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        TokenFunding calldata funding,
        TokenPermit calldata permit
    ) external payable tokenFundingLocked returns (address escrow) {
        return _createOrderAndFundWithToken(quote, sigR, sigS, sigV, funding, true, permit);
    }

    /// @dev The shared token-funded buy. `usePermit` runs EIP-2612 `permit(owner, spender, maxTokenIn, deadline, v,
    /// r, s)` before the pull; without it the caller's allowance must already cover `maxTokenIn`.
    function _createOrderAndFundWithToken(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        TokenFunding calldata funding,
        bool usePermit,
        TokenPermit memory permit
    ) private returns (address escrow) {
        if (msg.value != 0) revert NativeNotAccepted();
        if (quote.locker != msg.sender) revert NotLocker();
        if (quote.claimer != quote.provider || quote.locker == quote.provider) revert TokenFundingOnlyBuy();
        if (quote.amount == 0) revert NothingToFund();
        if (
            funding.token == address(0) || funding.weth == address(0) || funding.token == funding.weth
                || funding.token == funding.router || funding.token == address(this) || funding.weth == funding.router
        ) revert TokenNotSupported();
        if (funding.token.code.length == 0) revert TokenNotSupported();
        if (funding.router == address(0) || funding.router.code.length == 0) revert RouterHasNoCode();
        if (funding.weth.code.length == 0) revert WethHasNoCode();
        if (funding.maxTokenIn == 0) revert MaxTokenInZero();

        uint256 required = quote.amount + quote.fee;
        uint256 tokenBefore = _tokenBalance(funding.token);
        uint256 ethBefore = address(this).balance;

        if (usePermit) {
            if (!_tokenCall(
                    funding.token,
                    abi.encodeWithSelector(
                        bytes4(keccak256("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)")),
                        msg.sender,
                        address(this),
                        funding.maxTokenIn,
                        permit.deadline,
                        permit.v,
                        permit.r,
                        permit.s
                    )
                )) revert TokenPermitFailed();
        }
        _tokenTransferFrom(funding.token, msg.sender, address(this), funding.maxTokenIn);
        if (_tokenBalance(funding.token) != tokenBefore + funding.maxTokenIn) revert TokenBalanceMismatch();
        _tokenApprove(funding.token, funding.router, 0);
        _tokenApprove(funding.token, funding.router, funding.maxTokenIn);
        uint256 amountIn = ISwapRouter02(funding.router)
            .exactOutputSingle(
                ISwapRouter02.ExactOutputSingleParams({
                    tokenIn: funding.token,
                    tokenOut: funding.weth,
                    fee: funding.fee,
                    recipient: address(this),
                    amountOut: required,
                    amountInMaximum: funding.maxTokenIn,
                    sqrtPriceLimitX96: funding.sqrtPriceLimitX96
                })
            );
        if (amountIn > funding.maxTokenIn) revert TokenAccounting();
        _tokenApprove(funding.token, funding.router, 0);

        uint256 tokenAfterSwap = _tokenBalance(funding.token);
        if (tokenAfterSwap < tokenBefore) revert TokenAccounting();
        _activeWeth = funding.weth;
        (bool withdrawn,) = funding.weth.call(abi.encodeWithSelector(IWETH9.withdraw.selector, required));
        if (!withdrawn) revert WethWithdrawFailed();
        _activeWeth = address(0);
        if (address(this).balance != ethBefore + required) revert UnexpectedEth();

        uint256 leftover = tokenAfterSwap - tokenBefore;
        if (leftover > 0) _tokenTransfer(funding.token, msg.sender, leftover);
        if (_tokenBalance(funding.token) != tokenBefore) revert TokenAccounting();

        escrow = _create(quote, sigR, sigS, sigV, required);
        _emitOrderCreated(escrow, quote);
    }

    modifier tokenFundingLocked() {
        if (_tokenFundingActive) revert TokenFundingReentrant();
        _tokenFundingActive = true;
        _;
        _tokenFundingActive = false;
    }

    /// @notice Predict the order address without creating it.
    /// @dev THE ADDRESS IS STILL THE CONDITIONS: the CREATE2 init code is `proxy || conditions`, and the salt is
    /// the quote's own salt - exactly the shape the former full-contract creation used. The signature is inside the
    /// init code (the escrow verifies it at birth), so the prediction is computed with the SAME signature that will
    /// be submitted.
    function predict(OrderQuote.Quote calldata quote, bytes32 sigR, bytes32 sigS, uint8 sigV)
        external
        view
        returns (address)
    {
        bytes32 initCodeHash = keccak256(_cloneInitCode(quote, sigR, sigS, sigV));
        return
            address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), quote.salt, initCodeHash))))
            );
    }

    /// @dev The common birth of the escrow: the implementation checks, then CREATE2 of the clone,
    /// then `initialize` in the SAME transaction (there is no window in which a clone exists without conditions).
    /// The conditions are inside the init code; the cashier comes in the quote, not as an argument.
    function _create(OrderQuote.Quote calldata quote, bytes32 sigR, bytes32 sigS, uint8 sigV, uint256 value)
        private
        returns (address escrow)
    {
        // CORRECTION 2 (issue #114): the implementation must be present AND be the canonical one. Both checks run
        // before any money moves and before any code is deployed.
        address impl = implementation;
        if (impl.code.length == 0) revert ImplementationHasNoCode();
        if (impl.codehash != implementationCodeHash) revert ImplementationCodeMismatch();

        bytes32 salt = quote.salt;
        address existing = _escrowBySaltFor[quote.locker][salt];
        if (existing != address(0)) revert SaltAlreadyUsed(salt, existing);
        bytes memory initCode = _cloneInitCode(quote, sigR, sigS, sigV);
        assembly ("memory-safe") {
            escrow := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        if (escrow == address(0)) revert CloneFailed();
        _escrowBySaltFor[quote.locker][salt] = escrow;
        if (_escrowBySalt[salt] == address(0)) _escrowBySalt[salt] = escrow;
        // THE CONDITIONS AND THE MONEY ENTER TOGETHER, IN THE SAME TRANSACTION. `value` goes to the clone.
        NinseiEscrow(payable(escrow)).initialize{value: value}();
    }

    /// @dev One event shape for both entries, so a reader sees every order the same way.
    function _emitOrderCreated(address escrow, OrderQuote.Quote calldata quote) private {
        emit OrderCreated(
            escrow,
            quote.locker,
            quote.claimer,
            quote.commitHalfLocker,
            quote.commitHalfClaimer,
            quote.edPointLocker,
            quote.edPointClaimer,
            quote.edViewPointLocker,
            quote.amount,
            quote.xmrAmount,
            quote.readyBy,
            quote.t1,
            quote.salt,
            quote.registry,
            quote.provider,
            quote.quoteKey
        );
    }

    /// @dev ERC-20 calls accept the common forms: `true`, no return data (USDT-style), and refuse false or a
    /// malformed reply. The token is supplied by the caller and every balance around it is checked by the entry.
    function _tokenCall(address token, bytes memory data) private returns (bool success) {
        (bool ok, bytes memory reply) = token.call(data);
        if (!ok) return false;
        if (reply.length == 0) return true;
        if (reply.length != 32) return false;
        return abi.decode(reply, (uint256)) != 0;
    }

    function _tokenBalance(address token) private view returns (uint256 balance) {
        (bool ok, bytes memory reply) =
            token.staticcall(abi.encodeWithSelector(bytes4(keccak256("balanceOf(address)")), address(this)));
        if (!ok || reply.length != 32) revert TokenAccounting();
        balance = abi.decode(reply, (uint256));
    }

    function _tokenTransferFrom(address token, address from, address to, uint256 amount) private {
        if (!_tokenCall(
                token,
                abi.encodeWithSelector(bytes4(keccak256("transferFrom(address,address,uint256)")), from, to, amount)
            )) {
            revert TokenTransferFailed();
        }
    }

    function _tokenTransfer(address token, address to, uint256 amount) private {
        if (!_tokenCall(token, abi.encodeWithSelector(bytes4(keccak256("transfer(address,uint256)")), to, amount))) {
            revert TokenTransferFailed();
        }
    }

    function _tokenApprove(address token, address spender, uint256 amount) private {
        if (!_tokenCall(token, abi.encodeWithSelector(bytes4(keccak256("approve(address,uint256)")), spender, amount)))
        {
            revert TokenApprovalFailed();
        }
    }

    /// @dev THE INIT CODE OF ONE ORDER (issue #114). Three parts:
    ///   1. an 11-byte prologue that returns `runtimeLen` bytes of runtime, starting at code offset 0x0b:
    ///      `3d 61<len> 80 60 0b 3d 39 81 f3` (RETURNDATASIZE/PUSH2 len/DUP1/PUSH1 0x0b/RETURNDATASIZE/CODECOPY/DUP2/RETURN);
    ///   2. the 45-byte EIP-1167 minimal proxy `363d3d373d3d3d363d73<impl>5af43d82803e903d91602b57fd5bf3`;
    ///   3. the conditions: `abi.encode(quote, sigR, sigS, sigV)`.
    /// The clone's runtime is thus `proxy || conditions` (45 + 832 = 877 bytes), and the escrow reads a condition
    /// as a 32-byte word copied from its own code - never from storage.
    function _cloneInitCode(OrderQuote.Quote calldata quote, bytes32 sigR, bytes32 sigS, uint8 sigV)
        private
        view
        returns (bytes memory)
    {
        bytes memory conditions = abi.encode(quote, sigR, sigS, sigV);
        // The proxy prefix is a fixed 45-byte blob.
        // aderyn-fp-next-line(abi-encode-packed-hash-collision)
        bytes memory proxy = abi.encodePacked(
            hex"363d3d373d3d3d363d73", // the EIP-1167 proxy prologue
            implementation,
            hex"5af43d82803e903d91602b57fd5bf3" // the EIP-1167 proxy epilogue
        );
        // runtimeLen is 45 + 832 = 877, which needs more than one byte: the prologue is 11 bytes, hence offset 0x0b.
        uint256 runtimeLen = proxy.length + conditions.length;
        // THE LENGTH PREFIX IS TWO BYTES. The current set is 877 bytes, but a future condition must fail loudly rather
        // than be truncated into a clone with a cut tail.
        if (runtimeLen > type(uint16).max) revert InitCodeTooLarge();
        // The length prefix and the fixed layout make the concatenation unambiguous; the result is init code, not a
        // hash of user-chosen parts.
        // aderyn-fp-next-line(abi-encode-packed-hash-collision)
        return abi.encodePacked(
            hex"3d", // RETURNDATASIZE -> 0 (the future memory destination)
            bytes1(0x61), // PUSH2
            // Casting to uint16 is safe because `runtimeLen <= type(uint16).max` was checked above.
            // forge-lint: disable-next-line(unsafe-typecast)
            bytes2(uint16(runtimeLen)),
            hex"80600b3d3981f3", // DUP1 PUSH1 0x0b RETURNDATASIZE CODECOPY DUP2 RETURN
            proxy,
            conditions
        );
    }
}
