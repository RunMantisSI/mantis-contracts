// SPDX-License-Identifier: MIT
// Cumulative claim logic derived from Moth (2026); see LICENSE-Moth.txt.
pragma solidity 0.8.35;

import {CreditAsset, ICreditAsset} from "./CreditAsset.sol";

struct Withdrawal {
    address wallet;
    uint256 deposits;
    uint256 holder;
}

/// @notice Nonexpiring, fully funded owner entitlements denominated in USDC base units.
contract CreditClaims {
    using CreditAsset for ICreditAsset;

    ICreditAsset public immutable usdc;
    address public immutable vault;
    uint256 public totalEntitled;
    uint256 public totalClaimed;

    struct Amounts {
        uint256 deposits;
        uint256 holder;
    }

    mapping(address => Amounts) private entitled;
    mapping(address => Amounts) private claimed;
    bool private locked;

    error Unauthorized();
    error InsufficientBacking();
    error NothingToClaim();
    error ReentrantCall();

    event Claimed(address indexed wallet, uint256 deposits, uint256 holder);

    constructor(ICreditAsset usdc_) {
        usdc = usdc_;
        vault = msg.sender;
    }

    /// @dev The vault validates and funds the complete batch before this call.
    function record(uint256 newFunding, Withdrawal[] calldata withdrawals) external {
        if (msg.sender != vault) revert Unauthorized();
        if (locked) revert ReentrantCall();

        uint256 newTotal = totalEntitled + newFunding;
        if (usdc.balanceOf(address(this)) < newTotal - totalClaimed) revert InsufficientBacking();

        uint256 recorded = 0;
        for (uint256 i; i < withdrawals.length; ++i) {
            Withdrawal calldata item = withdrawals[i];
            Amounts storage right = entitled[item.wallet];
            if (item.deposits != 0) right.deposits += item.deposits;
            if (item.holder != 0) right.holder += item.holder;
            recorded += item.deposits + item.holder;
        }
        if (recorded != newFunding) revert InsufficientBacking();
        totalEntitled = newTotal;
    }

    function claimable(address wallet) public view returns (uint256 deposits, uint256 holder) {
        Amounts storage right = entitled[wallet];
        Amounts storage paid = claimed[wallet];
        return (right.deposits - paid.deposits, right.holder - paid.holder);
    }

    /// @notice The entitled wallet receives all funds it has not yet claimed.
    function claim() external returns (uint256 amount) {
        if (locked) revert ReentrantCall();
        locked = true;

        (uint256 deposits, uint256 holder) = claimable(msg.sender);
        amount = deposits + holder;
        if (amount == 0) revert NothingToClaim();
        if (usdc.balanceOf(address(this)) < totalEntitled - totalClaimed) revert InsufficientBacking();

        claimed[msg.sender] = entitled[msg.sender];
        totalClaimed += amount;
        emit Claimed(msg.sender, deposits, holder);
        usdc.send(msg.sender, amount);
        locked = false;
    }
}
