// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title EvergreenStaking
/// @notice Stake EVG once to boost your LP fee share in every Evergreen pool.
/// @dev Unstaking removes the boost immediately and releases tokens after a cooldown.
///      Pools read `stakeOf` / `totalStaked` when a user's boost is refreshed (deposit, withdraw, claim or `poke`).
contract EvergreenStaking {
    using SafeERC20 for IERC20;

    uint256 public constant COOLDOWN = 7 days;

    IERC20 public immutable evg;

    uint256 public totalStaked;
    mapping(address => uint256) public stakeOf;

    struct PendingUnstake {
        uint256 amount;
        uint256 readyAt;
    }

    mapping(address => PendingUnstake) public pendingUnstake;

    event Staked(address indexed user, uint256 amount);
    event UnstakeRequested(address indexed user, uint256 amount, uint256 readyAt);
    event Withdrawn(address indexed user, uint256 amount);

    error ZeroAmount();
    error InsufficientStake();
    error NotReady();

    constructor(IERC20 _evg) {
        evg = _evg;
    }

    function stake(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        evg.safeTransferFrom(msg.sender, address(this), amount);
        stakeOf[msg.sender] += amount;
        totalStaked += amount;
        emit Staked(msg.sender, amount);
    }

    /// @notice Stop counting `amount` toward your boost now; withdraw it after the cooldown.
    /// @dev Requesting again adds to the pending amount and restarts the cooldown.
    function requestUnstake(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (stakeOf[msg.sender] < amount) revert InsufficientStake();
        stakeOf[msg.sender] -= amount;
        totalStaked -= amount;
        PendingUnstake storage p = pendingUnstake[msg.sender];
        p.amount += amount;
        p.readyAt = block.timestamp + COOLDOWN;
        emit UnstakeRequested(msg.sender, amount, p.readyAt);
    }

    function withdraw() external {
        PendingUnstake memory p = pendingUnstake[msg.sender];
        if (p.amount == 0) revert ZeroAmount();
        if (block.timestamp < p.readyAt) revert NotReady();
        delete pendingUnstake[msg.sender];
        evg.safeTransfer(msg.sender, p.amount);
        emit Withdrawn(msg.sender, p.amount);
    }
}
