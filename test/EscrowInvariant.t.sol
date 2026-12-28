// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EscrowFuzzHarness} from "./fuzz/EscrowFuzzHarness.sol";

/// @title EscrowInvariant - the same harness, run by Foundry on every `forge test`
/// @dev The deep fuzzers (Echidna, Medusa) drive the identical contract from the manual workflow. This test
/// keeps a short campaign in the normal suite so a broken property is caught before someone remembers to run
/// the manual workflow.
contract EscrowInvariantTest {
    EscrowFuzzHarness private harness;

    function setUp() public {
        harness = new EscrowFuzzHarness();
    }

    /// @dev Foundry's invariant engine asks the test for its targets; the harness is the only contract whose
    /// actions are meant to be fuzzed.
    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(harness);
    }

    function invariant_windows_are_exact() public view {
        require(harness.echidna_windows_are_exact(), "a timed action disagreed with its window");
    }

    function invariant_outcomes_are_exclusive() public view {
        require(harness.echidna_outcomes_are_exclusive(), "claimed and refunded at once");
    }

    function invariant_bad_half_never_closes() public view {
        require(harness.echidna_bad_half_never_closes(), "a wrong half closed an order");
    }

    function invariant_closed_order_is_empty() public view {
        require(harness.echidna_closed_order_is_empty(), "a closed order kept ordinary deposit ETH");
    }

    function invariant_half_publication_is_exact() public view {
        require(harness.echidna_half_publication_is_exact(), "the revealed half does not match the closing path");
    }

    function invariant_tip_fits_the_payout() public view {
        require(harness.echidna_tip_fits_the_payout(), "tip above the payout");
    }

    function invariant_eth_is_conserved() public view {
        require(harness.echidna_eth_is_conserved(), "ETH created or destroyed");
    }

    function invariant_fee_only_after_claim() public view {
        require(harness.echidna_fee_only_after_claim(), "fee credited without a claim");
    }

    function invariant_provider_paid_once() public view {
        require(harness.echidna_provider_paid_once(), "provider paid more than once");
    }

    function invariant_locker_made_whole() public view {
        require(harness.echidna_locker_made_whole(), "refund did not return the deposit");
    }

    function invariant_bad_terms_is_exact() public view {
        require(harness.echidna_bad_terms_is_exact(), "BadTerms action stopped at an earlier refusal");
    }

    function invariant_bad_signature_is_exact() public view {
        require(harness.echidna_bad_signature_is_exact(), "a wrong signature created an order");
    }

    function invariant_salt_reuse_is_exact() public view {
        require(harness.echidna_salt_reuse_is_exact(), "a repeated salt created a second order");
    }

    function invariant_direct_initialize_is_exact() public view {
        require(harness.echidna_direct_initialize_is_exact(), "the implementation accepted initialize");
    }

    function invariant_reinitialize_is_exact() public view {
        require(harness.echidna_reinitialize_is_exact(), "a second initialize was not refused as AlreadyInitialized");
    }
}
