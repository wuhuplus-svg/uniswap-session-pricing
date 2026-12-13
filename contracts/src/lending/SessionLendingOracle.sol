// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {ISessionTypes} from "../interfaces/ISessionTypes.sol";
import {SessionPriceMath} from "../libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../oracle/SessionOracleAdapter.sol";

/// @title SessionLendingOracle
/// @notice Audited V2.1 "Second Price Ticker" for RWA Lending Markets (Aave / Morpho Curators):
///         - Remediates SC-M03:
///           1. Rejects uninitialized pools (`!policy.enabled`).
///           2. Never trusts caller-supplied `currentDexSpotWad` (anchors strictly to verified close/witness).
///           3. Caps off-hours liquidation grace buffer (`MAX_LIQUIDATION_GRACE_BPS = 300`, i.e., max 3%) and
///              clamps `(1 + grace) * liquidationLtv <= 95%` so underwater (>95% LTV) bad-debt positions are
///              NEVER blocked from protective liquidation even when `safeBandBps` is large.
///         - Remediates XL-L02: Exposes `enforceLiquidationAllowed(...)` reverting with
///           `SituationCode.LENDING_EQUITY_LEG_FROZEN` when off-hours grace buffer blocks a noise liquidation.
contract SessionLendingOracle is ISessionTypes {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 public constant MAX_LIQUIDATION_GRACE_BPS = 300; // Max 3.00% off-hours noise buffer
    uint256 public constant HARD_MAX_PROTECTED_LTV_BPS = 9500; // Never delay liquidation past 95% LTV

    TimelockedPolicyRegistry public immutable registry;
    SessionOracleAdapter public immutable oracleAdapter;

    error PolicyNotEnabled();
    error InvalidLiquidationLtv();
    error PositionHealthyDuringOpenMarket(uint256 healthFactorWad);

    constructor(TimelockedPolicyRegistry _registry, SessionOracleAdapter _oracleAdapter) {
        registry = _registry;
        oracleAdapter = _oracleAdapter;
    }

    /// @notice Returns the bubble-isolated safe lending valuation (in 1e18 WAD USD) for an RWA equity token
    function quoteRWAValuation(PoolId poolId, ActionClass action, bool isCollateral)
        external
        view
        returns (uint256 safePriceWad, SessionState state)
    {
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) revert PolicyNotEnabled();

        // Pass localSpot = 0 so unverified local DEX pumps or caller-spoofed prices NEVER move lending valuation
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, 0);
        state = snap.state;

        bool emergencyFlag = registry.isEmergencyOverride(poolId);
        if (
            registry.isPoolPaused(poolId) || state == SessionState.CORPORATE_PAUSED
                || state == SessionState.ORACLE_STALE
        ) {
            revert SessionPolicyBlocked(
                uint8(
                    state == SessionState.ORACLE_STALE
                        ? SituationCode.ORACLE_FEED_STALE
                        : SituationCode.CORPORATE_ACTION_HALT
                ),
                emergencyFlag,
                0,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }

        if (state == SessionState.REGULAR_OPEN || state == SessionState.REOPEN_DECAY) {
            return (snap.closePriceWad, state);
        }

        uint256 ref = snap.closePriceWad;
        if (action == ActionClass.BORROW) {
            if (isCollateral) {
                safePriceWad = FullMath.mulDiv(ref, BPS - policy.safeBandBps, BPS);
            } else {
                safePriceWad = FullMath.mulDiv(ref, BPS + policy.safeBandBps, BPS);
            }
        } else {
            safePriceWad = ref;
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
                || snap.state == SessionState.ORACLE_STALE
        ) {
            return (false, WAD);
        }

        bool isRegularLive = (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY);
        uint256 rwaBaseUsd = FullMath.mulDiv(rwaUnitsWad, snap.closePriceWad, WAD);

        uint256 collUsd = isRwaCollateral ? rwaBaseUsd : otherLegUsdWad;
        uint256 debtUsd = isRwaCollateral ? otherLegUsdWad : rwaBaseUsd;
        if (debtUsd == 0) return (false, type(uint256).max);

        if (isRegularLive) {
            uint256 maxBorrowable = FullMath.mulDiv(collUsd, liquidationLtvBps, BPS);
            healthFactorWad = FullMath.mulDiv(maxBorrowable, WAD, debtUsd);
            return (healthFactorWad < WAD, healthFactorWad);
        }

        // Off-hours bounded grace buffer: capped at <= 3% AND effective LTV <= 95% (prevents bad debt — SC-M03)
        uint256 graceBps =
            policy.safeBandBps < MAX_LIQUIDATION_GRACE_BPS ? policy.safeBandBps : MAX_LIQUIDATION_GRACE_BPS;
        uint256 effectiveLtvBps = FullMath.mulDiv(liquidationLtvBps, BPS + graceBps, BPS);
        if (effectiveLtvBps > HARD_MAX_PROTECTED_LTV_BPS) {
            effectiveLtvBps = HARD_MAX_PROTECTED_LTV_BPS;
        }

        uint256 protectedMaxDebt = FullMath.mulDiv(collUsd, effectiveLtvBps, BPS);
        healthFactorWad = FullMath.mulDiv(protectedMaxDebt, WAD, debtUsd);
        return (healthFactorWad < WAD, healthFactorWad);
    }

    /// @notice Guard entry point for lending liquidators; distinguishes corporate/stale halts (`resume=0`),
    ///         genuinely healthy positions (`PositionHealthyDuringOpenMarket`), and off-hours grace blocks (`LENDING_EQUITY_LEG_FROZEN`).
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
        if (snap.state == SessionState.ORACLE_STALE) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.ORACLE_FEED_STALE),
                emergency,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }

        bool allowed;
        (allowed, healthFactorWad) =
            canLiquidatePosition(rwaPoolId, isRwaCollateral, rwaUnitsWad, otherLegUsdWad, liquidationLtvBps);
        if (!allowed) {
            if (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY) {
                revert PositionHealthyDuringOpenMarket(healthFactorWad);
            }
            // Check whether position is healthy even without off-hours grace buffer
            uint256 rwaBaseUsd = FullMath.mulDiv(rwaUnitsWad, snap.closePriceWad, WAD);
            uint256 collUsd = isRwaCollateral ? rwaBaseUsd : otherLegUsdWad;
            uint256 debtUsd = isRwaCollateral ? otherLegUsdWad : rwaBaseUsd;
            if (debtUsd == 0 || FullMath.mulDiv(FullMath.mulDiv(collUsd, liquidationLtvBps, BPS), WAD, debtUsd) >= WAD) {
                revert PositionHealthyDuringOpenMarket(healthFactorWad);
            }
            revert SessionPolicyBlocked(
                uint8(SituationCode.LENDING_EQUITY_LEG_FROZEN),
                emergency,
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                snap.nextReopenTimestamp
            );
        }
    }
}
