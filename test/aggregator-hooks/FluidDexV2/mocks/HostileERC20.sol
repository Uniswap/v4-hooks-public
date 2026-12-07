// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal 18-decimal ERC20 whose code works against the hook: it can reject transfers to one recipient,
///         and its `balanceOf(account)` or `transfer(to, …)` can revert with arbitrary data (e.g. a forged
///         `QuoteResult`) for a chosen address.
contract HostileERC20 {
    error Blocked(address to);

    string public constant name = "Hostile";
    string public constant symbol = "HST";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) internal _balances;
    mapping(address => mapping(address => uint256)) public allowance;

    address public blockedRecipient; // transfers to it revert with Blocked
    address public balanceOfTrap; // balanceOf(it) reverts with trapData
    address public transferTrap; // transfer(it, …) reverts with trapData
    bytes public trapData;

    function mint(address to, uint256 amount) external {
        _balances[to] += amount;
        totalSupply += amount;
    }

    function setBlockedRecipient(address to) external {
        blockedRecipient = to;
    }

    function setBalanceOfTrap(address account, bytes calldata data) external {
        (balanceOfTrap, trapData) = (account, data);
    }

    function setTransferTrap(address to, bytes calldata data) external {
        (transferTrap, trapData) = (to, data);
    }

    function balanceOf(address account) external view returns (uint256) {
        if (account == balanceOfTrap && account != address(0)) _revertWith(trapData);
        return _balances[account];
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        if (to == blockedRecipient && to != address(0)) revert Blocked(to);
        if (to == transferTrap && to != address(0)) _revertWith(trapData);
        _balances[from] -= amount;
        _balances[to] += amount;
    }

    function _revertWith(bytes memory data) internal pure {
        assembly ("memory-safe") {
            revert(add(data, 32), mload(data))
        }
    }
}
