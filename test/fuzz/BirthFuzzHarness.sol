// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "../../OrderQuote.sol";
import {NinseiEscrow} from "../../NinseiEscrow.sol";
import {NinseiEscrowFactory} from "../../NinseiEscrowFactory.sol";
import {NinseiMakerRegistry} from "../../NinseiMakerRegistry.sol";

interface IBirthFuzzVm {
    function deal(address who, uint256 amount) external;
    function prank(address who) external;
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external returns (address);
}

/// @title BirthFuzzHarness - factory and registry state at the moment of birth
/// @notice Four pre-signed orders and a quote signed for the wrong factory are created, revoked and retried in a
///         fuzz-chosen order. Registration is read live from the real registry; the factory is not mocked.
contract BirthFuzzHarness {
    IBirthFuzzVm private constant VM = IBirthFuzzVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant PROVIDER_KEY = 0xA11CE;
    uint256 private constant SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 private constant ORDER_COUNT = 4;

    struct Signed {
        OrderQuote.Quote quote;
        bytes32 r;
        bytes32 s;
        uint8 v;
    }

    NinseiMakerRegistry public registry;
    NinseiEscrowFactory public factoryA;
    NinseiEscrowFactory public factoryB;
    address public provider;

    Signed[] private orders;
    Signed private crossOrder;
    bool[ORDER_COUNT] public created;

    bool public birthMismatch;
    bool public crossFactoryMismatch;
    bool public removeMismatch;

    constructor() payable {
        VM.deal(address(this), 100 ether);
        provider = VM.addr(PROVIDER_KEY);
        registry = new NinseiMakerRegistry();
        factoryA = new NinseiEscrowFactory();
        factoryB = new NinseiEscrowFactory();

        for (uint256 i = 0; i < ORDER_COUNT; i++) {
            OrderQuote.Quote memory q = _quote(i, address(factoryA.cashier()), keccak256(abi.encode("birth fuzz", i)));
            (uint8 v, bytes32 r, bytes32 s) =
                VM.sign(PROVIDER_KEY, OrderQuote.digest(q, address(factoryA), block.chainid));
            orders.push(Signed({quote: q, r: r, s: s, v: v}));
        }

        // Signed for factory A, but funded on factory B: the domain must refuse it.
        OrderQuote.Quote memory cross = _quote(99, address(factoryB.cashier()), keccak256("birth fuzz cross"));
        (uint8 cv, bytes32 cr, bytes32 cs) =
            VM.sign(PROVIDER_KEY, OrderQuote.digest(cross, address(factoryA), block.chainid));
        crossOrder = Signed({quote: cross, r: cr, s: cs, v: cv});
    }

    function _quote(uint256 nonce, address cashier, bytes32 salt) private view returns (OrderQuote.Quote memory) {
        return OrderQuote.Quote({
            provider: provider,
            quoteKey: provider,
            registry: address(registry),
            cashier: cashier,
            locker: address(this),
            claimer: provider,
            amount: 0.1 ether,
            readyBy: uint64(block.timestamp + 1 days),
            t1: uint64(block.timestamp + 2 days),
            salt: salt,
            commitHalfClaimer: _commit(keccak256(abi.encode("birth claimer", nonce))),
            edPointClaimer: bytes32(uint256(1)),
            chainId: block.chainid,
            feeBps: 0,
            fee: 0,
            feeRecipient: address(0xFEE),
            validUntil: uint64(block.timestamp + 365 days),
            nonce: nonce,
            xmrAmount: 1e12,
            claimTip: 0,
            commitHalfLocker: _commit(keccak256(abi.encode("birth locker", nonce))),
            edPointLocker: bytes32(uint256(2)),
            edViewPointLocker: bytes32(uint256(3))
        });
    }

    function _commit(bytes32 half) private pure returns (bytes32) {
        address pointAddress = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return bytes32(uint256(uint160(pointAddress)));
    }

    function registerAction() external {
        VM.prank(provider);
        try registry.set("https://maker.example", keccak256("birth meta"), 1, address(factoryA)) {}
        catch {
            birthMismatch = true;
        }
    }

    function removeAction() external {
        bool existed = registry.factoryOf(provider) != address(0);
        bool succeeded;
        VM.prank(provider);
        try registry.remove() {
            succeeded = true;
        } catch {}
        if (succeeded != existed) removeMismatch = true;
    }

    function createAction(uint8 index) external {
        uint256 slot = uint256(index) % ORDER_COUNT;
        Signed storage o = orders[slot];
        bool registered = registry.providerOf(provider) == provider;
        bool already = created[slot];
        bool expectedSuccess = registered && !already;
        bytes4 expectedReason =
            already ? NinseiEscrowFactory.SaltAlreadyUsed.selector : NinseiEscrow.WrongProvider.selector;
        bool succeeded;
        bytes4 reason;
        try factoryA.createOrderAndFund{value: o.quote.amount}(o.quote, o.r, o.s, o.v) {
            succeeded = true;
        } catch (bytes memory data) {
            if (data.length >= 4) reason = bytes4(data);
        }
        if (succeeded) created[slot] = true;
        if (succeeded != expectedSuccess) birthMismatch = true;
        else if (!succeeded && reason != expectedReason) birthMismatch = true;
    }

    /// @dev The same conditions signed for factory A, submitted to factory B, must stop at BadSignature.
    function crossFactoryAction() external {
        bool succeeded;
        bytes4 reason;
        try factoryB.createOrderAndFund{value: crossOrder.quote.amount}(
            crossOrder.quote, crossOrder.r, crossOrder.s, crossOrder.v
        ) {
            succeeded = true;
        } catch (bytes memory data) {
            if (data.length >= 4) reason = bytes4(data);
        }
        if (succeeded || reason != NinseiEscrow.BadSignature.selector) crossFactoryMismatch = true;
    }

    function echidna_birth_matches_registry() public view returns (bool) {
        return !birthMismatch && !removeMismatch;
    }

    function echidna_cross_factory_never_births() public view returns (bool) {
        return !crossFactoryMismatch;
    }

    function echidna_created_orders_are_findable() public view returns (bool) {
        for (uint256 i = 0; i < ORDER_COUNT; i++) {
            if (!created[i]) continue;
            bytes32 salt = orders[i].quote.salt;
            if (factoryA.escrowBySaltFor(address(this), salt) == address(0)) return false;
            if (factoryA.escrowBySalt(salt) == address(0)) return false;
        }
        return true;
    }

    function property_birth_matches_registry() external view returns (bool) {
        return echidna_birth_matches_registry();
    }

    function property_cross_factory_never_births() external view returns (bool) {
        return echidna_cross_factory_never_births();
    }

    function property_created_orders_are_findable() external view returns (bool) {
        return echidna_created_orders_are_findable();
    }
}
