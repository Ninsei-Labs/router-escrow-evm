// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrow} from "../NinseiEscrow.sol";
import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {OrderQuote} from "../OrderQuote.sol";

/// @dev A minimal Foundry cheat-code interface. Declared here rather than taken from forge-std: the project
/// deliberately has zero external dependencies, and the script is no exception.
interface Vm {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envAddress(string calldata name) external view returns (address);
    function envBytes32(string calldata name) external view returns (bytes32);
    function envUint(string calldata name) external view returns (uint256);
}

/// @notice A test order on a test network from an EXTERNAL signature: predict -> createOrderAndFund -> remainder.
///
/// WHY THE SIGNATURE COMES FROM OUTSIDE AND IS NOT COMPUTED HERE. The quote is signed by the provider's key, and
/// that key must not be kept in a deploy script: signing is a separate action of the node (rfq/orderQuoteV6.mjs).
/// The script only replays the order from already-signed fields and checks that `predict` matched the created address.
///
/// Environment variables (all required except FEE_RECIPIENT):
///   FACTORY, REGISTRY, CASHIER, PROVIDER, QUOTE_KEY, LOCKER, CLAIMER, AMOUNT_WEI, READY_BY, T1,
///   FEE_BPS, FEE_RECIPIENT, CLAIM_TIP, SALT, XMR_AMOUNT, SIG_R, SIG_S, SIG_V,
///   COMMIT_HALF_LOCKER, ED_POINT_LOCKER, ED_VIEW_POINT_LOCKER
contract TestOrder {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function _quote() private view returns (OrderQuote.Quote memory q) {
        q.provider = vm.envAddress("PROVIDER");
        q.quoteKey = vm.envAddress("QUOTE_KEY");
        q.registry = vm.envAddress("REGISTRY");
        // THE CASHIER IS A SIGNED FIELD: a quote replayed without it has a different termsHash.
        q.cashier = vm.envAddress("CASHIER");
        q.locker = vm.envAddress("LOCKER");
        q.claimer = vm.envAddress("CLAIMER");
        q.amount = vm.envUint("AMOUNT_WEI");
        q.readyBy = uint64(vm.envUint("READY_BY"));
        q.t1 = uint64(vm.envUint("T1"));
        q.salt = vm.envBytes32("SALT");
        q.commitHalfClaimer = vm.envBytes32("COMMIT_HALF_CLAIMER");
        q.edPointClaimer = vm.envBytes32("ED_POINT_CLAIMER");
        q.chainId = block.chainid;
        q.feeBps = vm.envUint("FEE_BPS");
        q.fee = q.amount * q.feeBps / 10000;
        q.feeRecipient = vm.envAddress("FEE_RECIPIENT");
        // THE TIP IS A SIGNED FIELD: a claim replays this exact figure, and zero is not a substitute.
        q.claimTip = vm.envUint("CLAIM_TIP");
        q.validUntil = uint64(vm.envUint("VALID_UNTIL"));
        q.nonce = vm.envUint("NONCE");
        // THE XMR SIDE OF THE DEAL (#110 step 3), in atomic units: part of the SIGNED set, so the order cannot be born
        // with an XMR amount other than the one the provider signed.
        q.xmrAmount = vm.envUint("XMR_AMOUNT");
    }

    function run() external returns (address escrowAddress, address predicted) {
        NinseiEscrowFactory factory = NinseiEscrowFactory(vm.envAddress("FACTORY"));
        OrderQuote.Quote memory q = _quote();
        bytes32 sigR = vm.envBytes32("SIG_R");
        bytes32 sigS = vm.envBytes32("SIG_S");
        uint8 sigV = uint8(vm.envUint("SIG_V"));
        bytes32 commitHalfLocker = vm.envBytes32("COMMIT_HALF_LOCKER");
        bytes32 edPointLocker = vm.envBytes32("ED_POINT_LOCKER");
        bytes32 edViewPointLocker = vm.envBytes32("ED_VIEW_POINT_LOCKER");

        // THE SIGNATURE IS CHECKED HERE IN ADVANCE: the factory address for the domain is its own address, so recovery
        // before sending says the escrow will accept this same quote. A bad field is found BEFORE the transaction.
        require(
            OrderQuote.recover(q, address(factory), block.chainid, sigR, sigS, sigV) == q.quoteKey,
            "the supplied signature does not recover to QUOTE_KEY for this factory"
        );

        predicted = factory.predict(q, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        // THE DEPOSIT AMOUNT FOLLOWS FROM THE DIRECTION: a buy (the provider takes the ETH) requires `amount + fee`
        // (the customer-locker pays the fee on top), a sell (the provider deposits) requires exactly `amount`.
        bool feeOnTop = (q.claimer == q.provider);
        uint256 need = feeOnTop ? q.amount + q.fee : q.amount;

        vm.startBroadcast();
        escrowAddress = factory.createOrderAndFund{value: need}(
            q, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker
        );
        vm.stopBroadcast();
        require(escrowAddress == predicted, "escrow address mismatch: predict() and createOrderAndFund() disagree");
        NinseiEscrow escrow = NinseiEscrow(payable(escrowAddress));
        require(
            escrow.provider() == q.provider && escrow.quoteKey() == q.quoteKey,
            "the order must carry the quote's origin"
        );
    }
}
