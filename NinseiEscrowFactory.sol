// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrow} from "./NinseiEscrow.sol";
import {OrderQuote} from "./OrderQuote.sol";

/// @title NinseiEscrowFactory - creation of one order's escrow
/// @notice There is no order registry here and there will not be: the list is rebuilt from events, so a client needs
/// neither our database nor access to our services - only the factory address and its deployment block.
/// @dev THE FACTORY HAS NO FEE SETTINGS. The rate and the recipient are part of the SIGNED order conditions
/// (decision #76) and the escrow takes them from there. The rate cap - the only constant - is held by the escrow.
/// The maker registry is likewise an ORDER parameter (decision 13) that the factory does not know.
/// @dev THE FACTORY DOES NOT MINT THE CASHIER. The cashier address arrives in the QUOTE itself (field `cashier`)
/// and is part of `termsHash` (#103).
/// @dev SINCE ISSUE #114 EVERY ORDER IS A CLONE. The factory deploys ONE implementation of NinseiEscrow in its
/// constructor and then, per order, an EIP-1167 minimal proxy of it (CREATE2). The conditions (the quote, the
/// signature and the depositor's three fields) are appended to the clone's RUNTIME CODE, so the escrow reads
/// them back without a single storage write at birth - and the clone's address still is a function of those
/// conditions (they are part of the init code), so `predict` and "the address is the conditions" both hold.
/// @dev THE IMPLEMENTATION ADDRESS LIVES IN STORAGE RATHER THAN `immutable`, AND THAT IS DELIBERATE. An
/// `immutable` would be baked into the factory's own deployed code; every factory deployed by a different
/// account would then get a different implementation (its own constructor deploys one), so two factories of
/// the SAME build would carry two different `extcodehash` values - and the interface policy "one code, one
/// hash" (a provider may run their own factory of the same code; the client checks the code) would break.
/// In storage the address does not touch the factory's code, so the code is one value for all deployments.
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
    /// @notice The depositor's signature over the quote digest is unfit or did not recover to `locker`:
    /// the conditions are covered by the provider's signature and the depositor's signature, and they cannot be changed.
    error BadDepositorSignature();
    /// @notice CREATE2 returned the zero address: the salt is already taken, or the init code is unusable.
    error CloneFailed();
    /// @notice THE IMPLEMENTATION HAS NO CODE (issue #114, correction 2). A DELEGATECALL to an address without
    /// code SUCCEEDS and returns nothing, so a clone created before its implementation would accept ETH and its
    /// `markReady`/`claim`/`refund` would appear to go through while doing NOTHING. The factory must never create
    /// such a clone, so it checks the code is present before every creation.
    error ImplementationHasNoCode();
    /// @notice THE IMPLEMENTATION'S CODE IS NOT THE EXPECTED ONE (issue #114, correction 2). The hash recorded at
    /// deployment must equal the live `codehash` of the implementation: otherwise the clones would execute
    /// foreign logic. The client checks the same pair (`implementation`, `implementationCodeHash`) on chain.
    error ImplementationCodeMismatch();

    /// @notice The shared implementation every order's clone delegatecalls. Deployed once, here, in the constructor.
    address public implementation;
    /// @notice `keccak256(type(NinseiEscrow).runtimeCode)`: the canonical hash the implementation's live `codehash`
    /// must equal. Recorded at deployment so the factory can re-check it on every creation, and read by clients
    /// so they check exactly what the factory checks.
    bytes32 public implementationCodeHash;

    /// @dev THE IMPLEMENTATION IS BORN HERE, ONCE PER FACTORY. The factory still takes no arguments: both its
    /// code-derived hash and the implementation's address are part of the code the interface policy checks.
    /// NinseiEscrow has no constructor arguments and NO IMMUTABLE FIELDS, so its runtime code (and therefore its
    /// code hash) is the same on every network: the value stored here is a protocol constant, not a per-deployment one.
    constructor() {
        NinseiEscrow impl = new NinseiEscrow();
        implementation = address(impl);
        implementationCodeHash = keccak256(type(NinseiEscrow).runtimeCode);
    }

    /// @notice The EIP-712 domain separator under which THIS factory's quotes are signed. The answer is public so
    /// that the node and the SDK can check the domain without building it their own way; the escrow computes it with
    /// the same code (`OrderQuote`), taking the factory's `msg.sender` and the live `block.chainid`.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return OrderQuote.domainSeparator(address(this), block.chainid);
    }

    /// @dev THERE ARE NO FUNCTIONS HERE THAT DO NOT MOVE MONEY: along with `fund()` the escrow lost its way to fill an
    /// empty shell, so `createOrder` (without money) is gone - it would create a shell that nothing could fill.
    function createOrderAndFund(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external payable returns (address escrow) {
        if (msg.value == 0) revert NothingToFund();
        if (quote.locker != msg.sender) revert NotLocker();
        escrow = _create(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        emit OrderCreated(
            escrow,
            quote.locker,
            quote.claimer,
            commitHalfLocker,
            quote.commitHalfClaimer,
            edPointLocker,
            quote.edPointClaimer,
            edViewPointLocker,
            quote.amount,
            quote.readyBy,
            quote.t1,
            quote.salt,
            quote.registry,
            quote.provider,
            quote.quoteKey
        );
    }

    /// @notice Predict the order address without creating it.
    /// @dev THE ADDRESS IS STILL THE CONDITIONS: the CREATE2 init code is `proxy || conditions`, and the salt is
    /// the quote's own salt - exactly the shape the former full-contract creation used. The signature is inside the
    /// init code (the escrow verifies it at birth), so the prediction is computed with the SAME signature that will
    /// be submitted.
    function predict(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external view returns (address) {
        bytes32 initCodeHash = keccak256(
            _cloneInitCode(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker)
        );
        return
            address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), quote.salt, initCodeHash))))
            );
    }

    /// @notice Create the order AND deposit the money when the DEPOSITOR is recovered FROM THEIR SIGNATURE over the QUOTE
    /// DIGEST. Anyone may send the transaction (issue #97, part A).
    function createOrderAndFundByDepositor(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 depositorR,
        bytes32 depositorS,
        uint8 depositorV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external payable returns (address escrow) {
        if (msg.value == 0) revert NothingToFund();
        address depositor = OrderQuote.recover(quote, address(this), block.chainid, depositorR, depositorS, depositorV);
        if (depositor == address(0) || depositor != quote.locker) revert BadDepositorSignature();
        escrow = _create(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        emit OrderCreated(
            escrow,
            quote.locker,
            quote.claimer,
            commitHalfLocker,
            quote.commitHalfClaimer,
            edPointLocker,
            quote.edPointClaimer,
            edViewPointLocker,
            quote.amount,
            quote.readyBy,
            quote.t1,
            quote.salt,
            quote.registry,
            quote.provider,
            quote.quoteKey
        );
    }

    /// @dev The common birth of the escrow for both paths: the implementation checks, then CREATE2 of the clone,
    /// then `initialize` in the SAME transaction (there is no window in which a clone exists without conditions).
    /// The conditions are inside the init code; the cashier comes in the quote, not as an argument.
    function _create(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) private returns (address escrow) {
        // CORRECTION 2 (issue #114): the implementation must be present AND be the canonical one. Both checks run
        // before any money moves and before any code is deployed.
        address impl = implementation;
        if (impl.code.length == 0) revert ImplementationHasNoCode();
        if (impl.codehash != implementationCodeHash) revert ImplementationCodeMismatch();

        bytes memory initCode =
            _cloneInitCode(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        bytes32 salt = quote.salt;
        assembly ("memory-safe") {
            escrow := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        if (escrow == address(0)) revert CloneFailed();
        // THE CONDITIONS AND THE MONEY ENTER TOGETHER, IN THE SAME TRANSACTION. `msg.value` goes to the clone.
        NinseiEscrow(payable(escrow)).initialize{value: msg.value}();
    }

    /// @dev THE INIT CODE OF ONE ORDER (issue #114). Three parts:
    ///   1. an 11-byte prologue that returns `runtimeLen` bytes of runtime, starting at code offset 0x0b:
    ///      `3d 61<len> 80 60 0b 3d 39 81 f3` (RETURNDATASIZE/PUSH2 len/DUP1/PUSH1 0x0b/RETURNDATASIZE/CODECOPY/DUP2/RETURN);
    ///   2. the 45-byte EIP-1167 minimal proxy `363d3d373d3d3d363d73<impl>5af43d82803e903d91602b57fd5bf3`;
    ///   3. the conditions: `abi.encode(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker)`.
    /// The clone's runtime is thus `proxy || conditions` (45 + 800 = 845 bytes), and the escrow reads a condition
    /// as a 32-byte word copied from its own code - never from storage.
    function _cloneInitCode(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) private view returns (bytes memory) {
        bytes memory conditions = abi.encode(
            quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker
        );
        bytes memory proxy = abi.encodePacked(
            hex"363d3d373d3d3d363d73", // the EIP-1167 proxy prologue
            implementation,
            hex"5af43d82803e903d91602b57fd5bf3" // the EIP-1167 proxy epilogue
        );
        // runtimeLen is 45 + 800 = 845, which needs more than one byte: the prologue is 11 bytes, hence offset 0x0b.
        uint256 runtimeLen = proxy.length + conditions.length;
        return abi.encodePacked(
            hex"3d", // RETURNDATASIZE -> 0 (the future memory destination)
            bytes1(0x61), // PUSH2
            bytes2(uint16(runtimeLen)),
            hex"80600b3d3981f3", // DUP1 PUSH1 0x0b RETURNDATASIZE CODECOPY DUP2 RETURN
            proxy,
            conditions
        );
    }
}
