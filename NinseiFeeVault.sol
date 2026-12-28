// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @title NinseiFeeVault - the fee cashier: ownerless, credited PER RECIPIENT
///
/// WHY IT EXISTS WHEN THE FEE COULD JUST BE SENT. Sending it immediately breaks settlement: a recipient
/// that does not accept ETH (a smart wallet without receive) would revert `claim()` ENTIRELY - and in the
/// reverse direction the XMR has already been sent by then, so the deal collapses on a foreign wallet's
/// refusal. The cashier accepts ETH ALWAYS, so that branch of refusal does not exist by construction: on
/// `claim` the fee is CREDITED to the recipient, and they withdraw it themselves, in a separate call.
///
/// HOW IT DIFFERS FROM THE FORMER CASHIER (the router). That one had an owner who changed the rate and the
/// roles; here there is NO owner and there cannot be one (decision #76): the cashier is a pure per-recipient
/// account, subordinate to no one. A recipient is the same across all of their orders, so there is one
/// withdrawal - not one per order.
///
/// WHY THERE IS NO receive(). ETH can come in ONLY through `depositFor`, so money never sits in the cashier
/// as "nobody's": the cashier has no owner who could sweep a stray balance, and the recipient has no way
/// either to appropriate what was not addressed to them. ETH forced in (selfdestruct) stays on the
/// contract - an accepted boundary, named in the doc.
contract NinseiFeeVault {
    /// @notice How much fee has been credited to the recipient and not yet withdrawn.
    mapping(address => uint256) public balanceOf;

    /// @notice Fee has been credited to the recipient. Crediting does NOT transfer ETH - `withdraw` does.
    event Credited(address indexed recipient, uint256 amount);
    /// @notice The recipient has withdrawn what was credited to itself.
    event Withdrawn(address indexed recipient, uint256 amount);
    /// @notice The recipient has withdrawn its credit to another address (the recovery path when the recipient
    /// cannot receive ETH itself).
    event WithdrawnTo(address indexed recipient, address indexed to, uint256 amount);

    /// @notice The zero address cannot be a recipient: the fee would go nowhere and burn.
    error ZeroRecipient();
    /// @notice The vault itself cannot be the recipient: its own credit could never be withdrawn by a person.
    error BadRecipient();
    /// @notice There is nothing to withdraw.
    error NothingToWithdraw();
    /// @notice The transfer to the recipient failed (for instance, they do not accept ETH). The accrual stays
    /// INTACT: retrying the withdrawal or changing the address chosen for the payout is the recipient's business,
    /// not other orders'.
    error TransferFailed();

    /// @notice CREDIT the fee to the recipient. Called by the escrow on `claim`; called from nowhere else,
    /// but not restricted either: crediting harms no one, and we add no extra checks on the money path.
    function depositFor(address recipient) external payable {
        if (recipient == address(0)) revert ZeroRecipient();
        if (recipient == address(this)) revert BadRecipient();
        balanceOf[recipient] += msg.value;
        emit Credited(recipient, msg.value);
    }

    /// @notice WITHDRAW your own credit to yourself. The amount is everything credited: there is no recipient
    /// argument, so it is impossible to aim at the wrong recipient, and the contract never keeps hidden
    /// leftovers. State is zeroed BEFORE the transfer: a wallet that refuses does not leave the accrual
    /// half-spent, and reentry cannot withdraw twice.
    // The recipient is msg.sender and the amount is its own credit.
    // aderyn-fp-next-line(eth-send-unchecked-address)
    function withdraw() external {
        _withdraw(payable(msg.sender), false);
    }

    /// @notice WITHDRAW your own credit to a chosen address. This is the recovery path for a recipient contract
    /// that cannot receive ETH at its own address: the credited address still calls the vault, but names a
    /// payable destination. Only the credited address can call it, and only its own credit moves.
    function withdrawTo(address payable to) external {
        if (to == address(0)) revert ZeroRecipient();
        if (to == address(this)) revert BadRecipient();
        _withdraw(to, true);
    }

    function _withdraw(address payable to, bool redirected) private {
        uint256 amount = balanceOf[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        balanceOf[msg.sender] = 0;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
        if (redirected) emit WithdrawnTo(msg.sender, to, amount);
        else emit Withdrawn(msg.sender, amount);
    }
}
