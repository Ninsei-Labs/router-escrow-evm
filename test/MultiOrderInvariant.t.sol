// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MultiOrderFuzzHarness} from "./fuzz/MultiOrderFuzzHarness.sol";

/// @title MultiOrderInvariant - live buy and sell orders in one factory and one cashier
/// @dev The short Foundry campaign runs the same properties as the manual Echidna/Medusa harness. It is the
/// regression that catches a cross-order leak before the long campaign runs.
contract MultiOrderInvariantTest {
    MultiOrderFuzzHarness private harness;

    function setUp() public {
        harness = new MultiOrderFuzzHarness();
    }

    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(harness);
    }

    function invariant_windows_are_exact() public view {
        require(harness.property_windows_are_exact(), "a timed action disagreed with its window");
    }

    function invariant_outcomes_are_exclusive() public view {
        require(harness.property_outcomes_are_exclusive(), "claimed and refunded at once");
    }

    function invariant_closed_order_is_empty() public view {
        require(harness.property_closed_order_is_empty(), "a closed order kept ETH");
    }

    function invariant_open_order_holds_its_deposit() public view {
        require(harness.property_open_order_holds_its_deposit(), "an open order lost or gained ETH");
    }

    function invariant_sell_payout_is_net() public view {
        require(harness.property_sell_payout_is_net(), "a sell paid the fee to its claimer");
    }

    function invariant_eth_is_conserved() public view {
        require(harness.property_eth_is_conserved(), "ETH created or destroyed");
    }

    function testSellClaimPaysNetOfFee() public {
        harness.claimFirstSellAction(5);
        require(harness.property_windows_are_exact(), "the sell claim did not follow its window");
        require(harness.property_sell_payout_is_net(), "a sell paid the fee to its claimer");
    }

    function invariant_terms_hash_never_moves() public view {
        require(harness.property_terms_hash_never_moves(), "termsHash changed after birth");
    }

    function invariant_predict_matches_birth() public view {
        require(harness.property_predict_matches_birth(), "predict changed after birth");
    }

    function invariant_vault_is_solvent() public view {
        require(harness.property_vault_is_solvent(), "vault ETH does not equal its credits");
    }

    function invariant_credit_is_per_claimed_order() public view {
        require(harness.property_credit_is_per_claimed_order(), "a recipient's credit is not its claimed fees");
    }

    function invariant_orders_are_distinct() public view {
        require(harness.property_orders_are_distinct(), "two orders share one escrow");
    }
}
