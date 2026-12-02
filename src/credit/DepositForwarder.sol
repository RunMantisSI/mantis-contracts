// SPDX-License-Identifier: MIT
// Derived from Moth (2026); see LICENSE-Moth.txt.
pragma solidity 0.8.35;

import {CreditAsset, ICreditAsset} from "./CreditAsset.sol";

/// @notice Holds USDC until the vault atomically sweeps and attributes it.
contract DepositForwarder {
    using CreditAsset for ICreditAsset;

    ICreditAsset private immutable usdc;
    address private immutable vault;

    error Unauthorized();

    constructor(ICreditAsset usdc_, address vault_) {
        usdc = usdc_;
        vault = vault_;
    }

    function flush(uint256 amount) external {
        if (msg.sender != vault) revert Unauthorized();
        usdc.send(vault, amount);
    }
}
