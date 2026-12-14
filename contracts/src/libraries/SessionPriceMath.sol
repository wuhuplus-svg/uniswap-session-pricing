// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {BitMath} from "v4-core/libraries/BitMath.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {TickBitmap} from "v4-core/libraries/TickBitmap.sol";
import {SwapMath} from "v4-core/libraries/SwapMath.sol";
import {LiquidityMath} from "v4-core/libraries/LiquidityMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";

/// @title SessionPriceMath
/// @notice Spot-invariant active pool TVL calculation, multi-tick `SwapMath` post-swap `sqrtPriceX96`
///         simulation (`C-01` & `M-04` defense), and overflow-safe WAD price conversions.
library SessionPriceMath {
    using StateLibrary for IPoolManager;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;
    uint256 internal constant MAX_TICK_WALK_STEPS = 16;

    /// @notice Saturates a `uint256` into `uint128` without modulo 2^128 wrap-around
    function saturateUint128(uint256 value) internal pure returns (uint128) {
        return value > type(uint128).max ? type(uint128).max : uint128(value);
    }

    /// @notice Converts pool `sqrtPriceX96` into 18-decimal WAD price (Quote units per 1 Stock unit)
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
                uint256 sq = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
                priceWad = FullMath.mulDiv(sq, scaleNum, Q192) / scaleDen;
            } else {
                uint256 ratioX96 = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), Q96);
                uint256 scaled = FullMath.mulDiv(ratioX96, scaleNum, Q96);
                priceWad = scaled / scaleDen;
            }
        } else {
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

    /// @notice True spot-price-invariant active virtual pool TVL in 18-decimal USD WAD (`2 * L * sqrt(P_close)`)
    /// @dev Completely independent of manipulated `sqrtPriceX96` on BOTH upward pumps and downward dumps (fixes H-03 & HIGH-05):
    ///      `TVL_WAD = 2 * L * sqrt(P_close_WAD * 10^{18 - d_s - d_q})`.
    function virtualActiveTvlUsdWad(
        uint128 liquidity,
        uint8 stockDecimals,
        uint8 quoteDecimals,
        uint256 anchorClosePriceWad
    ) internal pure returns (uint256) {
        if (liquidity == 0 || anchorClosePriceWad == 0) return 0;
        // sqrtPriceWad = sqrt(anchorClosePriceWad * 1e18) = 10^9 * sqrt(anchorClosePriceWad)
        uint256 sqrtPriceWad = anchorClosePriceWad <= type(uint256).max / WAD
            ? _sqrt(anchorClosePriceWad * WAD)
            : _sqrt(anchorClosePriceWad) * 1e9;

        // decExp = 36 - stockDecimals - quoteDecimals in [0, 36]; decScale = 10^9 * 10^{(36 - d_s - d_q)/2} = 10^{27 - (d_s + d_q)/2}
        uint256 decSum = uint256(stockDecimals) + uint256(quoteDecimals);
        uint256 decExp = decSum <= 36 ? (36 - decSum) : 0;
        uint256 decScale = _sqrt((10 ** decExp) * WAD);

        // Total scale of (decScale * sqrtPriceWad) is 10^9 * 10^18 = 10^27 -> divide by 1e9 then 1e18 for exact 18-dec WAD
        uint256 liqTimesDec = FullMath.mulDiv(uint256(liquidity) * 2, decScale, 1e9);
        return FullMath.mulDiv(liqTimesDec, sqrtPriceWad, WAD);
    }

    /// @notice Multi-tick `Pool.swap` mirror using `StateLibrary.getTickBitmap` + `SwapMath.computeSwapStep`
    ///         with per-step flash-loan-proof `maxUsableLiquidity` cap (fixes C-01, M-04, HIGH-02, L-05).
    function simulateMultiTickPostSqrtPriceX96(
        IPoolManager manager,
        PoolId poolId,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        int24 currentTick,
        uint128 liveLiquidity,
        uint128 maxUsableLiquidity,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        uint24 feePips
    ) internal view returns (uint160) {
        if (sqrtPriceX96 == 0 || amountSpecified == 0) return sqrtPriceX96;

        uint160 limit = sqrtPriceLimitX96;
        if (zeroForOne) {
            if (limit < TickMath.MIN_SQRT_PRICE + 1 || limit > sqrtPriceX96) {
                limit = TickMath.MIN_SQRT_PRICE + 1;
            }
        } else {
            if (limit > TickMath.MAX_SQRT_PRICE - 1 || limit < sqrtPriceX96) {
                limit = TickMath.MAX_SQRT_PRICE - 1;
            }
        }
        if (sqrtPriceX96 == limit) return sqrtPriceX96;

        // Clamp type(int256).min by +1 wei so SwapMath `-amountRemaining` never panics (fixes L-05)
        int256 amountRemaining = amountSpecified == type(int256).min ? type(int256).min + 1 : amountSpecified;
        bool exactInput = amountRemaining < 0;

        uint160 sqrtPriceCur = sqrtPriceX96;
        int24 tickCur = currentTick;
        uint128 stepLiquidity = liveLiquidity;

        for (uint256 step = 0; step < MAX_TICK_WALK_STEPS && amountRemaining != 0 && sqrtPriceCur != limit; step++) {
            (int24 tickNext, bool initialized) =
                _nextInitializedTickWithinOneWord(manager, poolId, tickCur, tickSpacing, zeroForOne);

            if (tickNext <= TickMath.MIN_TICK) {
                tickNext = TickMath.MIN_TICK;
            } else if (tickNext >= TickMath.MAX_TICK) {
                tickNext = TickMath.MAX_TICK;
            }

            uint160 sqrtPriceNext = TickMath.getSqrtPriceAtTick(tickNext);
            uint160 target = SwapMath.getSqrtPriceTarget(zeroForOne, sqrtPriceNext, limit);

            // Cap usable liquidity at flash-loan-proof EMA bound so intra-block flash-LP cannot mask swap impact (C-01)
            uint128 effectiveLiq = stepLiquidity < maxUsableLiquidity ? stepLiquidity : maxUsableLiquidity;
            if (effectiveLiq == 0) {
                sqrtPriceCur = target;
            } else {
                (uint160 nextP, uint256 amountIn, uint256 amountOut, uint256 feeAmt) =
                    SwapMath.computeSwapStep(sqrtPriceCur, target, effectiveLiq, amountRemaining, feePips);
                sqrtPriceCur = nextP;

                if (exactInput) {
                    uint256 consumed = amountIn + feeAmt;
                    uint256 remAbs;
                    unchecked {
                        remAbs = uint256(-amountRemaining);
                    }
                    amountRemaining = consumed >= remAbs ? int256(0) : -int256(remAbs - consumed);
                } else {
                    uint256 remOut = uint256(amountRemaining);
                    amountRemaining = amountOut >= remOut ? int256(0) : int256(remOut - amountOut);
                }
            }

            if (sqrtPriceCur == sqrtPriceNext) {
                if (initialized) {
                    (, int128 liquidityNet) = manager.getTickLiquidity(poolId, tickNext);
                    if (zeroForOne) liquidityNet = -liquidityNet;
                    stepLiquidity = _safeAddLiquidityDelta(stepLiquidity, liquidityNet);
                }
                tickCur = zeroForOne ? tickNext - 1 : tickNext;
            } else if (sqrtPriceCur != sqrtPriceX96) {
                tickCur = TickMath.getTickAtSqrtPrice(sqrtPriceCur);
            }
        }

        // Conservative fallback if >16 tick-bitmap words were traversed without exhausting amountRemaining
        if (amountRemaining != 0 && sqrtPriceCur != limit) {
            uint128 tailLiq = stepLiquidity < maxUsableLiquidity ? stepLiquidity : maxUsableLiquidity;
            if (tailLiq == 0) return limit;
            (sqrtPriceCur,,,) = SwapMath.computeSwapStep(sqrtPriceCur, limit, tailLiq, amountRemaining, feePips);
        }

        return sqrtPriceCur;
    }

    function _nextInitializedTickWithinOneWord(
        IPoolManager manager,
        PoolId poolId,
        int24 tick,
        int24 tickSpacing,
        bool lte
    ) private view returns (int24 next, bool initialized) {
        unchecked {
            int24 compressed = TickBitmap.compress(tick, tickSpacing);
            if (lte) {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = manager.getTickBitmap(poolId, wordPos) & mask;
                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * tickSpacing
                    : (compressed - int24(uint24(bitPos))) * tickSpacing;
            } else {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
                uint256 mask = ~((uint256(1) << bitPos) - 1);
                uint256 masked = manager.getTickBitmap(poolId, wordPos) & mask;
                initialized = masked != 0;
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * tickSpacing
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * tickSpacing;
            }
        }
    }

    function _safeAddLiquidityDelta(uint128 x, int128 y) private pure returns (uint128) {
        if (y < 0) {
            uint128 absY = y == type(int128).min ? (uint128(1) << 127) : uint128(-y);
            return absY >= x ? 0 : x - absY;
        }
        return LiquidityMath.addDelta(x, y);
    }

    function _sqrt(uint256 x) private pure returns (uint256 z) {
        if (x == 0) return 0;
        uint256 y = x;
        z = 1;
        if (y >= 0x100000000000000000000000000000000) { y >>= 128; z <<= 64; }
        if (y >= 0x10000000000000000) { y >>= 64; z <<= 32; }
        if (y >= 0x100000000) { y >>= 32; z <<= 16; }
        if (y >= 0x10000) { y >>= 16; z <<= 8; }
        if (y >= 0x100) { y >>= 8; z <<= 4; }
        if (y >= 0x10) { y >>= 4; z <<= 2; }
        if (y >= 0x8) { z <<= 1; }
        for (uint256 i = 0; i < 7; i++) {
            z = (z + x / z) >> 1;
        }
        uint256 z1 = x / z;
        return z < z1 ? z : z1;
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
}
