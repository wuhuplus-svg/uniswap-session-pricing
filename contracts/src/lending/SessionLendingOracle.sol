// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {ISessionTypes} from "../interfaces/ISessionTypes.sol";
import {ContinuousCurveMath} from "../libraries/ContinuousCurveMath.sol";
import {SessionPriceMath} from "../libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../oracle/SectorCorrelationRegistry.sol";

/// @title SessionLendingOracle
/// @notice Audited V3.1 Zero-Custody "Second Price Ticker" for RWA Lending Markets (Morpho / Aave Curators):
///         - Remediates CRITICAL-01 / H-01: Blocks `REOPEN_AWAITING_FEED` in `quoteRWAValuation`,
///           `canLiquidatePosition`, and `enforceLiquidationAllowed`, and keys peer forecasts to `snap.lastRegularCloseAt`.
///         - Remediates M-05: Caps off-hours RWA collateral liquidation & valuation prices at `min(peerFair, close)`
///           (and RWA debt at `max(peerFair, close)`) so upward off-hours DEX peer rallies can never shield `>95%` LTV
///           underwater bad-debt positions from liquidation.
contract SessionLendingOracle is ISessionTypes {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    int256 internal constant IWAD = 1e18;
    int256 public constant MAX_PEER_LENDING_SHIFT_WAD = 0.30e18; // Smooth +-30% tanh saturation on peer factor
    uint256 public constant MAX_LIQUIDATION_GRACE_BPS = 300; // Max 3.00% off-hours noise buffer
    uint256 public constant HARD_MAX_PROTECTED_LTV_BPS = 9500; // Never delay liquidation past 95% LTV

    TimelockedPolicyRegistry public immutable registry;
    SessionOracleAdapter public immutable oracleAdapter;
    SectorCorrelationRegistry public immutable sectorRegistry;

    error PolicyNotEnabled();
    error InvalidLiquidationLtv();
    error PositionHealthyDuringOpenMarket(uint256 healthFactorWad);

    constructor(
        TimelockedPolicyRegistry _registry,
        SessionOracleAdapter _oracleAdapter,
        SectorCorrelationRegistry _sectorRegistry
    ) {
        registry = _registry;
        oracleAdapter = _oracleAdapter;
        sectorRegistry = _sectorRegistry;
    }

    /// @notice Returns the self-pump-immune peer-predicted fair valuation (in 1e18 WAD USD) for an RWA equity token
    function quoteRWAValuation(PoolId poolId, ActionClass action, bool isCollateral)
        public
        view
        returns (uint256 safePriceWad, SessionState state)
    {
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) revert PolicyNotEnabled();

        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, 0);
        state = snap.state;
        bool emergencyFlag = registry.isEmergencyOverride(poolId);

        if (registry.isPoolPaused(poolId) || state == SessionState.CORPORATE_PAUSED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.CORPORATE_ACTION_HALT),
                emergencyFlag,
                0,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (state == SessionState.ORACLE_STALE || snap.closePriceWad == 0) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.ORACLE_FEED_STALE),
                emergencyFlag,
                0,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (state == SessionState.REOPEN_AWAITING_FEED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.REOPEN_AWAITING_FIRST_PRINT),
                emergencyFlag,
                0,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                snap.sessionOpenTimestamp
            );
        }

        if (state == SessionState.REGULAR_OPEN || state == SessionState.REOPEN_DECAY) {
            return (snap.closePriceWad, state);
        }

        uint256 peerFairWad = _computePeerIsolatedFairPrice(poolId, policy, snap);
        uint256 conservativeBase = isCollateral
            ? (peerFairWad < snap.closePriceWad ? peerFairWad : snap.closePriceWad)
            : (peerFairWad > snap.closePriceWad ? peerFairWad : snap.closePriceWad);

        if (action == ActionClass.BORROW) {
            safePriceWad = isCollateral
                ? FullMath.mulDiv(conservativeBase, BPS - policy.lendingHaircutBps, BPS)
                : FullMath.mulDiv(conservativeBase, BPS + policy.lendingHaircutBps, BPS);
        } else {
            safePriceWad = conservativeBase;
        }
    }

    /// @notice Evaluates whether a credit position involving a closed-session RWA leg may be liquidated
    function canLiquidatePosition(
        PoolId rwaPoolId,
        bool isRwaCollateral,
        uint256 rwaUnitsWad,
        uint256 otherLegUsdWad,
        uint16 liquidationLtvBps
    ) public view returns (bool allowed, uint256 healthFactorWad) {
        SessionPolicy memory policy = registry.getPolicy(rwaPoolId);
        if (!policy.enabled) revert PolicyNotEnabled();
        if (liquidationLtvBps == 0 || liquidationLtvBps >= HARD_MAX_PROTECTED_LTV_BPS) {
            revert InvalidLiquidationLtv();
        }

        SessionSnapshot memory snap = oracleAdapter.evaluateSession(rwaPoolId, policy, 0);
        if (
            registry.isPoolPaused(rwaPoolId) || snap.state == SessionState.CORPORATE_PAUSED
                || snap.state == SessionState.ORACLE_STALE || snap.state == SessionState.REOPEN_AWAITING_FEED
                || snap.closePriceWad == 0
        ) {
            return (false, WAD);
        }

        bool isRegularLive = (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY);
        uint256 refPriceWad =
            _conservativeOffHoursRefPrice(rwaPoolId, policy, snap, isRegularLive, isRwaCollateral);
        uint256 rwaBaseUsd = FullMath.mulDiv(rwaUnitsWad, refPriceWad, WAD);

        uint256 collUsd = isRwaCollateral ? rwaBaseUsd : otherLegUsdWad;
        uint256 debtUsd = isRwaCollateral ? otherLegUsdWad : rwaBaseUsd;
        if (debtUsd == 0) return (false, type(uint256).max);

        if (isRegularLive) {
            uint256 maxBorrowable = FullMath.mulDiv(collUsd, liquidationLtvBps, BPS);
            healthFactorWad = FullMath.mulDiv(maxBorrowable, WAD, debtUsd);
            return (healthFactorWad < WAD, healthFactorWad);
        }

        uint256 graceBps = policy.lendingHaircutBps < MAX_LIQUIDATION_GRACE_BPS
            ? policy.lendingHaircutBps
            : MAX_LIQUIDATION_GRACE_BPS;
        uint256 effectiveLtvBps = FullMath.mulDiv(liquidationLtvBps, BPS + graceBps, BPS);
        if (effectiveLtvBps > HARD_MAX_PROTECTED_LTV_BPS) {
            effectiveLtvBps = HARD_MAX_PROTECTED_LTV_BPS;
        }

        uint256 protectedMaxDebt = FullMath.mulDiv(collUsd, effectiveLtvBps, BPS);
        healthFactorWad = FullMath.mulDiv(protectedMaxDebt, WAD, debtUsd);
        return (healthFactorWad < WAD, healthFactorWad);
    }

    /// @notice Guard entry point for lending liquidators
    function enforceLiquidationAllowed(
        PoolId rwaPoolId,
        bool isRwaCollateral,
        uint256 rwaUnitsWad,
        uint256 otherLegUsdWad,
        uint16 liquidationLtvBps
    ) external view returns (uint256 healthFactorWad) {
        SessionPolicy memory policy = registry.getPolicy(rwaPoolId);
        if (!policy.enabled) revert PolicyNotEnabled();
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(rwaPoolId, policy, 0);
        bool emergency = registry.isEmergencyOverride(rwaPoolId);

        if (registry.isPoolPaused(rwaPoolId) || snap.state == SessionState.CORPORATE_PAUSED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.CORPORATE_ACTION_HALT),
                emergency,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (snap.state == SessionState.ORACLE_STALE || snap.closePriceWad == 0) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.ORACLE_FEED_STALE),
                emergency,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (snap.state == SessionState.REOPEN_AWAITING_FEED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.REOPEN_AWAITING_FIRST_PRINT),
                emergency,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                snap.sessionOpenTimestamp
            );
        }

        bool allowed;
        (allowed, healthFactorWad) =
            canLiquidatePosition(rwaPoolId, isRwaCollateral, rwaUnitsWad, otherLegUsdWad, liquidationLtvBps);
        if (!allowed) {
            if (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY) {
                revert PositionHealthyDuringOpenMarket(healthFactorWad);
            }
            uint256 refPriceWad =
                _conservativeOffHoursRefPrice(rwaPoolId, policy, snap, false, isRwaCollateral);
            uint256 rwaBaseUsd = FullMath.mulDiv(rwaUnitsWad, refPriceWad, WAD);
            uint256 collUsd = isRwaCollateral ? rwaBaseUsd : otherLegUsdWad;
            uint256 debtUsd = isRwaCollateral ? otherLegUsdWad : rwaBaseUsd;
            if (debtUsd == 0 || FullMath.mulDiv(FullMath.mulDiv(collUsd, liquidationLtvBps, BPS), WAD, debtUsd) >= WAD)
            {
                revert PositionHealthyDuringOpenMarket(healthFactorWad);
            }
            revert SessionPolicyBlocked(
                uint8(SituationCode.LENDING_EQUITY_LEG_FROZEN),
                emergency,
                SessionPriceMath.saturateUint128(refPriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                snap.nextReopenTimestamp
            );
        }
    }

    function _conservativeOffHoursRefPrice(
        PoolId poolId,
        SessionPolicy memory policy,
        SessionSnapshot memory snap,
        bool isRegularLive,
        bool isRwaCollateral
    ) internal view returns (uint256) {
        if (isRegularLive) return snap.closePriceWad;
        uint256 peerFairWad = _computePeerIsolatedFairPrice(poolId, policy, snap);
        return isRwaCollateral
            ? (peerFairWad < snap.closePriceWad ? peerFairWad : snap.closePriceWad)
            : (peerFairWad > snap.closePriceWad ? peerFairWad : snap.closePriceWad);
    }

    function _computePeerIsolatedFairPrice(PoolId poolId, SessionPolicy memory policy, SessionSnapshot memory snap)
        internal
        view
        returns (uint256)
    {
        if (policy.sectorId == bytes32(0) || address(sectorRegistry) == address(0)) {
            return snap.closePriceWad;
        }
        (,, int256 peerOnlyHatWad,) = sectorRegistry.evaluatePeerPrediction(
            policy.sectorId, poolId, snap.lastRegularCloseAt, policy.lendingHaircutBps, 0, 0
        );
        if (peerOnlyHatWad == 0) return snap.closePriceWad;

        int256 absHat = peerOnlyHatWad >= 0 ? peerOnlyHatWad : -peerOnlyHatWad;
        int256 negTwoScaled =
            absHat > 10e18 ? int256(-42e18) : (-2 * absHat * IWAD) / MAX_PEER_LENDING_SHIFT_WAD;
        uint256 eNeg2 = ContinuousCurveMath.expWad(negTwoScaled);
        uint256 tanhAbs = FullMath.mulDiv(WAD - eNeg2, WAD, WAD + eNeg2);
        int256 smoothShiftWad = int256(FullMath.mulDiv(uint256(MAX_PEER_LENDING_SHIFT_WAD), tanhAbs, WAD));
        if (peerOnlyHatWad < 0) smoothShiftWad = -smoothShiftWad;

        return FullMath.mulDiv(snap.closePriceWad, ContinuousCurveMath.expWad(smoothShiftWad), WAD);
    }
}
