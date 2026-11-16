// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiFeeVault} from "../../NinseiFeeVault.sol";

/// @dev A FEE RECIPIENT THAT RE-ENTERS `withdraw` from inside its own payout, while the vault still holds enough ETH
/// to pay it once more. The vault zeroes the credit before the transfer, so the inner call finds nothing to withdraw
/// and the recipient ends with exactly its own credit; a vault that zeroed it after the transfer would pay this
/// recipient again out of other recipients' credit. Shared by the unit test and the multi-order fuzz harness.
contract ReentrantFeeRecipient {
    NinseiFeeVault private immutable vault;

    constructor(NinseiFeeVault vault_) {
        vault = vault_;
    }

    function pull() external {
        vault.withdraw();
    }

    receive() external payable {
        if (address(vault).balance >= msg.value) {
            try vault.withdraw() {} catch {}
        }
    }
}
