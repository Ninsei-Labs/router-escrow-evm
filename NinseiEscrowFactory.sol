// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrow} from "./NinseiEscrow.sol";
import {OrderQuote} from "./OrderQuote.sol";

/// @title NinseiEscrowFactory - creation of one order's escrow
/// @notice There is no order registry here and there will not be: the list is rebuilt from events, so a client needs
/// neither our database nor access to our services - only the factory address and its deployment block.
/// @dev THE FACTORY HAS NO FEE SETTINGS. The rate and the recipient used to live in its immutable fields; now
/// they are part of the SIGNED order conditions (decision #76) and the escrow takes them from there. The rate cap -
/// the only constant - is held by the escrow, not the factory. The maker registry is likewise an ORDER parameter
/// (decision 13) that the factory does not know: it only passes on what is signed.
/// @dev THE FACTORY DOES NOT MINT THE CASHIER. It used to be born here, one per factory, and the factory smeared the
/// interface fee across the cashiers of ALL makers: withdrawal had to happen from each one (#103). Now the cashier
/// address arrives in the QUOTE itself (field `cashier`), like the registry address, and is part of `termsHash`.
/// Therefore the factory code does not depend on its deployment (no immutable fields), and a provider may have
/// THEIR OWN factory of the same code - the client checks its code (extcodehash), see the interface policy.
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
            abi.encodePacked(
                type(NinseiEscrow).creationCode,
                abi.encode(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker)
            )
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

    /// @dev The common birth of the escrow for both paths. The cashier is inside the quote, not a separate argument.
    function _create(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) private returns (address escrow) {
        escrow = address(
            new NinseiEscrow{salt: quote.salt, value: msg.value}(
                quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker
            )
        );
    }
}
