// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

interface ICreditAsset {
    function decimals() external view returns (uint8);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);
}

library CreditAsset {
    error TransferFailed();
    error InexactTransfer();

    function send(ICreditAsset asset, address to, uint256 amount) internal {
        _move(asset, address(this), to, amount, abi.encodeCall(ICreditAsset.transfer, (to, amount)));
    }

    function pull(ICreditAsset asset, address from, uint256 amount) internal {
        address to = address(this);
        _move(asset, from, to, amount, abi.encodeCall(ICreditAsset.transferFrom, (from, to, amount)));
    }

    function _move(ICreditAsset asset, address from, address to, uint256 amount, bytes memory callData) private {
        uint256 fromBefore = asset.balanceOf(from);
        uint256 toBefore = asset.balanceOf(to);
        (bool ok, bytes memory returned) = address(asset).call(callData);
        if (!ok || (returned.length != 0 && (returned.length != 32 || abi.decode(returned, (uint256)) != 1))) {
            revert TransferFailed();
        }
        if (
            fromBefore < amount || asset.balanceOf(from) != fromBefore - amount
                || asset.balanceOf(to) != toBefore + amount
        ) {
            revert InexactTransfer();
        }
    }
}
