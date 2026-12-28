// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VaultFuzzHarness} from "./fuzz/VaultFuzzHarness.sol";

/// @title VaultInvariant - the cashier as an open system under stateful fuzzing
contract VaultInvariantTest {
    VaultFuzzHarness private harness;

    function setUp() public {
        harness = new VaultFuzzHarness();
    }

    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(harness);
    }

    function invariant_credits_match_model() public view {
        require(harness.echidna_credits_match_model(), "vault credits diverged from the shadow ledger");
    }

    function invariant_vault_balance_is_credits_plus_forced() public view {
        require(harness.echidna_vault_balance_is_credits_plus_forced(), "vault balance is not credits plus forced ETH");
    }

    function invariant_forced_eth_never_becomes_credit() public view {
        require(harness.echidna_forced_eth_never_becomes_credit(), "forced ETH moved into a credit");
    }

    function testDirectDepositAndForcedEthAreSeparate() public {
        harness.depositAction(0, 1 ether);
        harness.forceEthAction(1 ether);
        harness.withdrawToAction(0, 2);
        require(harness.property_credits_match_model(), "credits diverged from the shadow ledger");
        require(harness.property_vault_balance_is_credits_plus_forced(), "forced ETH moved into credits");
    }
}
