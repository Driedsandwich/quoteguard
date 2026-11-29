// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

library QuoteMath {
    uint16 internal constant BPS = 10_000;

    function adverseDistance(bool isBid, uint128 quote, uint128 referencePrice) internal pure returns (uint256) {
        if (isBid && quote > referencePrice) return uint256(quote) - referencePrice;
        if (!isBid && quote < referencePrice) return uint256(referencePrice) - quote;
        return 0;
    }

    function breached(bool isBid, uint128 quote, uint128 referencePrice, uint16 limitBps) internal pure returns (bool) {
        return adverseDistance(isBid, quote, referencePrice) * BPS > uint256(referencePrice) * limitBps;
    }
}
