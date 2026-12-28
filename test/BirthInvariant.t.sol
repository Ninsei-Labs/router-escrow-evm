// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BirthFuzzHarness} from "./fuzz/BirthFuzzHarness.sol";

/// @title BirthInvariant - registry and factory state at the moment of order birth
contract BirthInvariantTest {
    BirthFuzzHarness private harness;

    function setUp() public {
        harness = new BirthFuzzHarness();
    }

    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(harness);
    }

    function invariant_birth_matches_registry() public view {
        require(harness.echidna_birth_matches_registry(), "birth did not follow live registry state");
    }

    function invariant_cross_factory_never_births() public view {
        require(harness.echidna_cross_factory_never_births(), "a cross-factory quote birthed an order");
    }

    function invariant_created_orders_are_findable() public view {
        require(harness.echidna_created_orders_are_findable(), "a created order is not findable by salt");
    }

    function testRevocationBeforeBirthRefuses() public {
        harness.registerAction();
        harness.removeAction();
        harness.createAction(0);
        require(!harness.created(0), "an order was born after its provider was removed");
        require(harness.property_birth_matches_registry(), "birth did not follow live registry state");
    }

    function testRegisteredBirthAndCrossFactoryRefusal() public {
        harness.registerAction();
        harness.createAction(0);
        require(harness.created(0), "a registered provider did not birth an order");
        require(harness.property_created_orders_are_findable(), "a created order is not findable by salt");
        harness.crossFactoryAction();
        require(harness.property_cross_factory_never_births(), "a cross-factory quote birthed an order");
    }
}
