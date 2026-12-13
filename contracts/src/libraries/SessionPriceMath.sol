// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/libraries/FullMath.sol";

/// @title SessionPriceMath
/// @notice Overflow- and underflow-safe conversions between Uniswap v4 `sqrtPriceX96`,
///         liquidity reserves, and 18-decimal quote-per-stock WAD prices (`1e18` = $1.00/share).
library SessionPriceMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;

    /// @notice Saturates a `uint256` into `uint128` without modulo 2^128 wrap-around
    function saturateUint128(uint256 value) internal pure returns (uint128) {
        return value > type(uint128).max ? type(uint128).max : uint128(value);
    }

    /// @notice Converts pool `sqrtPriceX96` into 18-decimal WAD price (Quote units per 1 Stock unit)
    /// @dev Preserves full precision across `[TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE]`
    ///      for both `isStockCurrency0 == true` and `isStockCurrency0 == false` (fixes SC-H03).
    function sqrtPriceX96ToPriceWad(
        uint160 sqrtPriceX96,
        bool isStockCurrency0,
        uint8 stockDecimals,
        uint8 quoteDecimals
    ) internal pure returns (uint256 priceWad) {
        if (sqrtPriceX96 == 0) return 0;

        uint256 scaleNum = WAD * (10 ** uint256(stockDecimals));
        uint256 scaleDen = 10 ** uint256(quoteDecimals);

        if (isStockCurrency0) {
            if (sqrtPriceX96 < Q96) {
                // sq < 2^192 fits directly in uint256 without intermediate Q96 truncation
                uint256 sq = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
                priceWad = FullMath.mulDiv(sq, scaleNum, Q192) / scaleDen;
            } else {
                uint256 ratioX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
                uint256 scaled = FullMath.mulDiv(ratioX96, scaleNum, Q96);
                priceWad = scaled / scaleDen;
            }
        } else {
            // currency0 = quote, currency1 = stock -> quote/stock = 2^192 / sqrtPriceX96^2
            if (sqrtPriceX96 < Q96) {
                uint256 sq = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
                uint256 invWad = FullMath.mulDiv(Q192, scaleNum, sq);
                priceWad = invWad / scaleDen;
            } else {
                uint256 ratioX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
                uint256 invWad = FullMath.mulDiv(Q96, scaleNum, ratioX96);
                priceWad = invWad / scaleDen;
            }
        }
    }

    /// @notice Estimates active virtual stock reserve (in raw stock units) from v4 in-range `liquidity` and `sqrtPriceX96`
    /// @dev Immune to singleton `PoolManager` ERC-6909 Claim balance spoofing (fixes SC-M05):
    ///      - If stock is currency0: virtual x = L * 2^96 / sqrtPriceX96
    ///      - If stock is currency1: virtual y = L * sqrtPriceX96 / 2^96
    function virtualStockReserve(uint128 liquidity, uint160 sqrtPriceX96, bool isStockCurrency0)
        internal
        pure
        returns (uint256)
    {
        if (liquidity == 0 || sqrtPriceX96 == 0) return 0;
        if (isStockCurrency0) {
            return FullMath.mulDiv(uint256(liquidity), Q96, uint256(sqrtPriceX96));
        } else {
            return FullMath.mulDiv(uint256(liquidity), uint256(sqrtPriceX96), Q96);
        }
    }

    /// @notice Estimates post-swap `sqrtPriceX96` from current `liquidity` and `amountSpecified` to prevent
    ///         single-swap low-fee sweeps across the entire surge curve (fixes SC-M04).
    function estimatePostSqrtPriceX96(
        uint160 sqrtPriceX96,
        uint128 liquidity,
        bool zeroForOne,
        int256 amountSpecified
    ) internal pure returns (uint160) {
        if (liquidity == 0 || sqrtPriceX96 == 0 || amountSpecified == 0) return sqrtPriceX96;
        uint256 absAmt = amountSpecified < 0 ? uint256(-amountSpecified) : uint256(amountSpecified);

        if (zeroForOne) {
            // Price moves down (token0 in or token1 out)
            if (amountSpecified < 0) {
                // ExactIn token0: sqrtP' = L * sqrtP / (L + dx * sqrtP / 2^96)
                uint256 dxScaled = FullMath.mulDiv(absAmt, uint256(sqrtPriceX96), Q96);
                uint256 denom = uint256(liquidity) + dxScaled;
                uint256 next = FullMath.mulDiv(uint256(liquidity), uint256(sqrtPriceX96), denom);
                return next < 4295128740 ? 4295128740 : uint160(next);
            } else {
                // ExactOut token1: deltaSqrtP = dy * 2^96 / L
                uint256 dSqrt = FullMath.mulDiv(absAmt, Q96, uint256(liquidity));
                return dSqrt >= uint256(sqrtPriceX96) ? 4295128740 : uint160(uint256(sqrtPriceX96) - dSqrt);
            }
        } else {
            // Price moves up (token1 in or token0 out)
            if (amountSpecified < 0) {
                // ExactIn token1: sqrtP' = sqrtP + dy * 2^96 / L
                uint256 dSqrt = FullMath.mulDiv(absAmt, Q96, uint256(liquidity));
                uint256 next = uint256(sqrtPriceX96) + dSqrt;
                return next > type(uint160).max ? type(uint160).max : uint160(next);
            } else {
                // ExactOut token0: sqrtP' = L * sqrtP / (L - dx * sqrtP / 2^96)
                uint256 dxScaled = FullMath.mulDiv(absAmt, uint256(sqrtPriceX96), Q96);
                if (dxScaled >= uint256(liquidity)) return type(uint160).max;
                uint256 next = FullMath.mulDiv(uint256(liquidity), uint256(sqrtPriceX96), uint256(liquidity) - dxScaled);
                return next > type(uint160).max ? type(uint160).max : uint160(next);
            }
        }
    }

    /// @notice Normalizes a raw token amount (`decimals <= 18`) to 18 decimals
    function toWad(uint256 rawAmount, uint8 decimals) internal pure returns (uint256) {
        if (decimals == 18) return rawAmount;
        if (decimals < 18) return rawAmount * (10 ** uint256(18 - decimals));
        return rawAmount / (10 ** uint256(decimals - 18));
    }

    /// @notice Converts an 18-decimal WAD amount back to raw token decimals
    function fromWad(uint256 wadAmount, uint8 decimals) internal pure returns (uint256) {
        if (decimals == 18) return wadAmount;
        if (decimals < 18) return wadAmount / (10 ** uint256(18 - decimals));
        return wadAmount * (10 ** uint256(decimals - 18));
    }

    /// @notice Computes realized execution price (in 1e18 WAD quote per 1 stock) from raw swap amounts
    function realizedPriceWad(
        uint256 rawStockAmount,
        uint256 rawQuoteAmount,
        uint8 stockDecimals,
        uint8 quoteDecimals
    ) internal pure returns (uint256) {
        uint256 stockWad = toWad(rawStockAmount, stockDecimals);
        if (stockWad == 0) return 0;
        uint256 quoteWad = toWad(rawQuoteAmount, quoteDecimals);
        return FullMath.mulDiv(quoteWad, WAD, stockWad);
    }
}
