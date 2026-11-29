// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice A scripted reference pool with integer quote units per base unit.
contract PricePool {
    error Unauthorized();
    error InvalidPrice();
    error UnexpectedSequence();

    event Price(uint256 price, uint256 seq);

    address public immutable updater;
    uint128 public price = 100;
    uint256 public seq;

    constructor(address priceUpdater) {
        if (priceUpdater == address(0)) revert Unauthorized();
        updater = priceUpdater;
    }

    function updatePrice(uint128 nextPrice, uint256 expectedSeq) external {
        if (msg.sender != updater) revert Unauthorized();
        if (expectedSeq != seq + 1) revert UnexpectedSequence();
        if (nextPrice == 0 || nextPrice == price) revert InvalidPrice();
        price = nextPrice;
        seq = expectedSeq;
        emit Price(nextPrice, expectedSeq);
    }
}
