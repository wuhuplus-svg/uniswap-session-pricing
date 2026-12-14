// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/libraries/FullMath.sol";
import {ISessionTypes} from "../interfaces/ISessionTypes.sol";

/// @title ContinuousCurveMath
/// @notice Pure C-infinity continuous fixed-point transcendental math (1e18 WAD) for
///         Softplus-integrated Sigmoid dynamic LP fee curves and peer-factor pricing.
/// @dev Remediates M-03 (`WAD << 128` full uint256 range reduction in `lnWad` for 14+ digits precision across 0..2^256-1).
library ContinuousCurveMath {
    uint256 internal constant WAD = 1e18;
    int256 internal constant IWAD = 1e18;
    int256 internal constant LN2_WAD = 693147180559945309; // ln(2) * 1e18
    uint256 internal constant SQRT2_WAD = 1414213562373095049; // sqrt(2) * 1e18
    int256 internal constant EXP_MIN_INPUT = -42_000_000_000_000_000_000; // -42.0 * 1e18
    int256 internal constant EXP_MAX_INPUT = 130_000_000_000_000_000_000; // +130.0 * 1e18
    uint256 internal constant MIDPOINT_STITCH_DW = 1e14; // 1e-4 WAD (<0.005 pip Taylor & FD match)
    uint24 internal constant MAX_V4_FEE_PIPS = 999_900; // 99.99% safe v4 dynamic fee bound

    error LogOfZero();
    error ExpOverflow();

    /// @notice Natural logarithm ln(x / 1e18) * 1e18 for x > 0 (14+ digits precision across full uint256, strictly monotonic)
    function lnWad(uint256 x) internal pure returns (int256) {
        if (x == 0) revert LogOfZero();
        if (x == WAD) return 0;

        int256 k = 0;
        uint256 m = x;

        // Full uint256 range reduction (up to 128 + 127 = 255 > log2(2^256 / 1e18) = 196.21 — fixes M-03)
        if (m >= (WAD << 128)) { m >>= 128; k += 128; }
        if (m >= (WAD << 64))  { m >>= 64;  k += 64; }
        if (m >= (WAD << 32))  { m >>= 32;  k += 32; }
        if (m >= (WAD << 16))  { m >>= 16;  k += 16; }
        if (m >= (WAD << 8))   { m >>= 8;   k += 8; }
        if (m >= (WAD << 4))   { m >>= 4;   k += 4; }
        if (m >= (WAD << 2))   { m >>= 2;   k += 2; }
        if (m >= (WAD << 1))   { m >>= 1;   k += 1; }

        while (m < WAD) {
            m <<= 1;
            k -= 1;
        }

        // Center m tightly into [0.7071e18, 1.4142e18] so |y| <= 0.17157
        if (m >= SQRT2_WAD) {
            m = (m + 1) >> 1;
            k += 1;
        }

        int256 im = int256(m);
        int256 y = ((im - IWAD) * IWAD) / (im + IWAD);
        int256 y2 = (y * y) / IWAD;

        int256 term = y;
        int256 series = term;
        term = (term * y2) / IWAD; series += term / 3;
        term = (term * y2) / IWAD; series += term / 5;
        term = (term * y2) / IWAD; series += term / 7;
        term = (term * y2) / IWAD; series += term / 9;
        term = (term * y2) / IWAD; series += term / 11;
        term = (term * y2) / IWAD; series += term / 13;

        return k * LN2_WAD + 2 * series;
    }

    /// @notice Natural exponential exp(x / 1e18) * 1e18 (13+ digits precision)
    function expWad(int256 x) internal pure returns (uint256) {
        if (x <= EXP_MIN_INPUT) return 0;
        if (x == 0) return WAD;
        if (x >= EXP_MAX_INPUT) revert ExpOverflow();

        int256 k = x >= 0 ? (x + LN2_WAD / 2) / LN2_WAD : (x - LN2_WAD / 2) / LN2_WAD;
        int256 r = x - k * LN2_WAD;

        int256 p = IWAD + (r / 10);
        p = IWAD + (r * p) / (9 * IWAD);
        p = IWAD + (r * p) / (8 * IWAD);
        p = IWAD + (r * p) / (7 * IWAD);
        p = IWAD + (r * p) / (6 * IWAD);
        p = IWAD + (r * p) / (5 * IWAD);
        p = IWAD + (r * p) / (4 * IWAD);
        p = IWAD + (r * p) / (3 * IWAD);
        p = IWAD + (r * p) / (2 * IWAD);
        p = IWAD + (r * p) / IWAD;

        uint256 up = uint256(p);
        if (k >= 0) {
            return up << uint256(k);
        } else {
            uint256 shift = uint256(-k);
            return shift >= 256 ? 0 : (up >> shift);
        }
    }

    /// @notice Overflow-proof Softplus: ln(1 + exp(w)) = max(0, w) + ln(1 + exp(-|w|)) in 1e18 WAD
    function softplusWad(int256 w) internal pure returns (uint256) {
        uint256 posPart = w > 0 ? uint256(w) : 0;
        int256 negAbs = w >= 0 ? -w : w;
        uint256 expNeg = expWad(negAbs);
        if (expNeg == 0) return posPart;
        int256 logTerm = lnWad(WAD + expNeg);
        return posPart + (logTerm > 0 ? uint256(logTerm) : 0);
    }

    /// @notice Overflow-proof Logistic Sigmoid: 1 / (1 + exp(-w)) in [0, 1e18] WAD
    function sigmoidWad(int256 w) internal pure returns (uint256) {
        if (w >= 0) {
            uint256 eNeg = expWad(-w);
            return FullMath.mulDiv(WAD, WAD, WAD + eNeg);
        } else {
            uint256 ePos = expWad(w);
            return FullMath.mulDiv(ePos, WAD, WAD + ePos);
        }
    }

    /// @notice Overflow-proof squared hyperbolic tangent: tanh^2(v) in [0, 1e18] WAD
    function tanhSqWad(int256 v) internal pure returns (uint256) {
        if (v == 0) return 0;
        int256 absV = v >= 0 ? v : -v;
        int256 negTwoAbs = absV > 30e18 ? EXP_MIN_INPUT : -2 * absV;
        uint256 eNeg2 = expWad(negTwoAbs);
        uint256 tanhAbs = FullMath.mulDiv(WAD - eNeg2, WAD, WAD + eNeg2);
        return FullMath.mulDiv(tanhAbs, tanhAbs, WAD);
    }

    /// @notice Exact calibration shift w0 = ln((f_max - f_base) / (f_base - f_min)) in 1e18 WAD
    function computeCenterShiftW0(uint24 minFeePips, uint24 normalFeePips, uint24 maxSurgeFeePips)
        internal
        pure
        returns (int256 w0Wad)
    {
        if (maxSurgeFeePips <= normalFeePips || normalFeePips <= minFeePips) {
            return 0;
        }
        uint256 ratioWad = FullMath.mulDiv(
            uint256(maxSurgeFeePips - normalFeePips), WAD, uint256(normalFeePips - minFeePips)
        );
        return lnWad(ratioWad);
    }

    /// @notice Evaluates the C-infinity Softplus path-integrated continuous LP fee (in Uniswap v4 pips, 1e-6)
    ///         across directional standardized residual interval [uPreWad, uPostWad].
    function computeContinuousPathFeePips(
        ISessionTypes.SessionPolicy memory policy,
        int256 uPreWad,
        int256 uPostWad,
        int256 peerOnlyHatReturnWad
    ) internal pure returns (uint24) {
        if (policy.maxSurgeFeePips <= policy.normalFeePips || policy.normalFeePips <= policy.minFeePips) {
            return policy.normalFeePips;
        }

        int256 kWad = int256(uint256(policy.slopeKMillis)) * 1e15;
        if (kWad <= 0) return policy.normalFeePips;

        int256 w0Wad = computeCenterShiftW0(policy.minFeePips, policy.normalFeePips, policy.maxSurgeFeePips);
        int256 wPre = _clampScaledArg(uPreWad, kWad) - w0Wad;
        int256 wPost = _clampScaledArg(uPostWad, kWad) - w0Wad;

        uint256 avgSigmoidWad;
        uint256 absDw = wPost >= wPre ? uint256(wPost - wPre) : uint256(wPre - wPost);

        if (absDw < MIDPOINT_STITCH_DW) {
            int256 wMid = (wPre / 2) + (wPost / 2);
            avgSigmoidWad = sigmoidWad(wMid);
        } else {
            uint256 sp1 = softplusWad(wPre);
            uint256 sp2 = softplusWad(wPost);
            uint256 dSp = sp2 >= sp1 ? (sp2 - sp1) : (sp1 - sp2);
            avgSigmoidWad = FullMath.mulDiv(dSp, WAD, absDw);
            if (avgSigmoidWad > WAD) avgSigmoidWad = WAD;
        }

        uint256 spanPips = uint256(policy.maxSurgeFeePips - policy.minFeePips);
        uint256 scaledTwice = FullMath.mulDiv(spanPips * 2, avgSigmoidWad, WAD);
        uint256 basePlusSigPips = uint256(policy.minFeePips) + ((scaledTwice + 1) >> 1);

        uint256 driftExtraPips = 0;
        if (policy.sectorDriftGammaPips > 0 && policy.driftScaleBps > 0 && peerOnlyHatReturnWad != 0) {
            int256 scaleWad = int256(uint256(policy.driftScaleBps)) * 1e14;
            int256 clampedHat =
                peerOnlyHatReturnWad > 20e18 ? int256(20e18) : (peerOnlyHatReturnWad < -20e18 ? int256(-20e18) : peerOnlyHatReturnWad);
            int256 scaledDrift = (clampedHat * IWAD) / scaleWad;
            uint256 tSq = tanhSqWad(scaledDrift);
            driftExtraPips = FullMath.mulDiv(uint256(policy.sectorDriftGammaPips), tSq, WAD);
        }

        uint256 totalPips = basePlusSigPips + driftExtraPips;
        if (totalPips < policy.minFeePips) totalPips = policy.minFeePips;
        if (totalPips > MAX_V4_FEE_PIPS) totalPips = MAX_V4_FEE_PIPS;
        return uint24(totalPips);
    }

    function _clampScaledArg(int256 uWad, int256 kWad) private pure returns (int256) {
        int256 uClamped = uWad > 1e21 ? int256(1e21) : (uWad < -1e21 ? int256(-1e21) : uWad);
        return (uClamped * kWad) / IWAD;
    }
}
