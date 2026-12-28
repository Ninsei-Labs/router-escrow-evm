// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiFeeVault} from "../../NinseiFeeVault.sol";

interface IVaultFuzzVm {
    function deal(address who, uint256 amount) external;
    function prank(address who) external;
}

/// @title VaultFuzzHarness - the cashier as an open, non-closed system
/// @notice The fee vault accepts deposits from anyone, keeps forced ETH outside its credits, and lets only the
///         credited address withdraw its own credit. This harness drives real `depositFor`, `withdraw` and
///         `withdrawTo` calls together with forced ETH and keeps a shadow ledger for every recipient.
contract VaultFuzzHarness {
    IVaultFuzzVm private constant VM = IVaultFuzzVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    NinseiFeeVault public vault;

    mapping(address => uint256) public expectedCredit;
    uint256 public expectedTotal;
    uint256 public forcedEth;
    bool public actionMismatch;

    constructor() payable {
        VM.deal(address(this), 100 ether);
        vault = new NinseiFeeVault();
    }

    receive() external payable {}

    function _recipient(uint8 who) private pure returns (address) {
        uint8 slot = who % 3;
        if (slot == 0) return address(0x101);
        if (slot == 1) return address(0x202);
        return address(0x303);
    }

    function _withdrawTarget(uint8 target) private view returns (address) {
        uint8 slot = target % 4;
        if (slot == 0) return address(0);
        if (slot == 1) return address(vault);
        if (slot == 2) return address(this);
        return address(0xCAFE);
    }

    /// @dev Permissionless direct credit. The vault has no receive(): this is the only ordinary inflow.
    function depositAction(uint8 who, uint256 amount) external {
        amount = amount % 1 ether;
        if (amount == 0 || address(this).balance < amount) return;
        address recipient = _recipient(who);
        vault.depositFor{value: amount}(recipient);
        expectedCredit[recipient] += amount;
        expectedTotal += amount;
    }

    function withdrawAction(uint8 who) external {
        address recipient = _recipient(who);
        uint256 credit = expectedCredit[recipient];
        bool expectedSuccess = credit > 0;
        bool succeeded;
        VM.prank(recipient);
        try vault.withdraw() {
            succeeded = true;
        } catch {}
        if (succeeded != expectedSuccess) {
            actionMismatch = true;
            return;
        }
        if (succeeded) {
            expectedCredit[recipient] = 0;
            expectedTotal -= credit;
        }
    }

    function withdrawToAction(uint8 who, uint8 target) external {
        address recipient = _recipient(who);
        address to = _withdrawTarget(target);
        uint256 credit = expectedCredit[recipient];
        bool targetValid = to != address(0) && to != address(vault);
        bool expectedSuccess = credit > 0 && targetValid;
        bool succeeded;
        VM.prank(recipient);
        try vault.withdrawTo(payable(to)) {
            succeeded = true;
        } catch {}
        if (succeeded != expectedSuccess) {
            actionMismatch = true;
            return;
        }
        if (succeeded) {
            expectedCredit[recipient] = 0;
            expectedTotal -= credit;
        }
    }

    /// @dev Forced ETH is outside the ledger. It raises the vault balance and never any recipient's credit.
    function forceEthAction(uint256 amount) external {
        amount = amount % 1 ether;
        if (amount == 0) return;
        VM.deal(address(vault), address(vault).balance + amount);
        forcedEth += amount;
    }

    function echidna_credits_match_model() public view returns (bool) {
        if (actionMismatch) return false;
        for (uint8 i = 0; i < 3; i++) {
            address recipient = _recipient(i);
            if (vault.balanceOf(recipient) != expectedCredit[recipient]) return false;
        }
        return true;
    }

    function echidna_vault_balance_is_credits_plus_forced() public view returns (bool) {
        return address(vault).balance == expectedTotal + forcedEth;
    }

    function echidna_forced_eth_never_becomes_credit() public view returns (bool) {
        for (uint8 i = 0; i < 3; i++) {
            address recipient = _recipient(i);
            if (vault.balanceOf(recipient) > expectedCredit[recipient]) return false;
        }
        return forcedEth == address(vault).balance - expectedTotal;
    }

    function property_credits_match_model() external view returns (bool) {
        return echidna_credits_match_model();
    }

    function property_vault_balance_is_credits_plus_forced() external view returns (bool) {
        return echidna_vault_balance_is_credits_plus_forced();
    }

    function property_forced_eth_never_becomes_credit() external view returns (bool) {
        return echidna_forced_eth_never_becomes_credit();
    }
}
