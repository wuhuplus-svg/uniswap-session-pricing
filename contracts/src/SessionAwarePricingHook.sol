// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";

import {ISessionTypes} from "./interfaces/ISessionTypes.sol";
import {ContinuousCurveMath} from "./libraries/ContinuousCurveMath.sol";
import {SessionPriceMath} from "./libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "./TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "./oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "./oracle/SectorCorrelationRegistry.sol";

/// @title SessionAwarePricingHook
/// @notice Audited V3.1 Zero-Custody Reference Uniswap v4 Hook Standard for Session-Aware RWA Pricing (#26297).
/// @dev Security & quantitative remediations included:
///      - C-01 & M-04 / HIGH-02: Multi-tick `Pool.swap` bitmap simulation + 2-pass net-of-fee `SwapMath`
///        fixed-point iteration capped by flash-loan-proof per-pool EMA liquidity (`min(liveLiq, emaLiq)`).
///      - C-02: Enables `afterAddLiquidity` & `afterRemoveLiquidity` (`0x15C0` zero-custody flags, zero LP lockups)
///        to synchronize end-of-tx liquidity & immediately ratchet down `emaLiquidity` / `packedEmaDepths` on withdrawal.
///      - H-02: Never bails out to `normalFeePips` on `postSpotWad == 0`; clamps zero floor to `1 wei` (`maxSurgeFeePips`).
///      - HIGH-03 / M-07 & L-05: Enforces 64-byte `SwapHookData` max-fee guard across ALL states (including `REOPEN_DECAY`)
///        and reverts `InvalidSwapHookData()` on malformed non-empty `hookData`.
///      - HIGH-04: Clamps `u >= 0` on inventory-diverging catch-up trades (zero LVR subsidy below `normalFeePips`)
///        and makes `REOPEN_DECAY` gap- and direction-aware.
///      - MEDIUM-01 & MEDIUM-05 & L-03: Unified continuous off-hours curve (`0.00 bps` extended/closed boundary jump),
///        post-impact standalone cross-chain witness evaluation, and `DynamicFeeRequired()` check on `afterInitialize`.
contract SessionAwarePricingHook is IHooks, ISessionTypes {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant WAD = 1e18;
    int256 internal constant IWAD = 1e18;
    uint256 public constant LIQ_EMA_TAU_SECONDS = 15 minutes;

    struct LiquidityCheckpoint {
        uint128 emaLiquidity;
        uint128 lastSpotLiquidity;
        uint40 updatedAt;
        uint40 lastAddTs;
        uint128 sameTsAddedLiq;
    }

    IPoolManager public immutable poolManager;
    TimelockedPolicyRegistry public immutable registry;
    SessionOracleAdapter public immutable oracleAdapter;
    SectorCorrelationRegistry public immutable sectorRegistry;

    mapping(PoolId => LiquidityCheckpoint) public poolLiquidityCheckpoints;

    error OnlyPoolManager();
    error HookCallbackNotImplemented();
    error DynamicFeeRequired();
    error InvalidSwapHookData();

    modifier onlyPoolManager() {
        _checkPoolManager();
        _;
    }

    function _checkPoolManager() internal view {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
    }

    constructor(
        IPoolManager _poolManager,
        TimelockedPolicyRegistry _registry,
        SessionOracleAdapter _oracleAdapter,
        SectorCorrelationRegistry _sectorRegistry,
        bool validateAddressBits
    ) {
        poolManager = _poolManager;
        registry = _registry;
        oracleAdapter = _oracleAdapter;
        sectorRegistry = _sectorRegistry;

        if (validateAddressBits) {
            Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
        }
    }

    /// @notice Zero-custody, zero-LP-lockup v4 hook permissions (`0x15C0`)
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: true,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: true,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @inheritdoc IHooks
    function afterInitialize(address, PoolKey calldata key, uint160, int24)
        external
        override
        onlyPoolManager
        returns (bytes4)
    {
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert DynamicFeeRequired();
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        uint24 initFee = policy.enabled ? policy.normalFeePips : 500;
        poolManager.updateDynamicLPFee(key, initFee);
        return IHooks.afterInitialize.selector;
    }

    /// @inheritdoc IHooks
    function afterAddLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4, BalanceDelta) {
        uint128 addedLiq = params.liquidityDelta > 0 ? SessionPriceMath.saturateUint128(uint256(params.liquidityDelta)) : 0;
        _syncPoolLiquidityAndSectorDepth(key.toId(), addedLiq, 0);
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @inheritdoc IHooks
    function afterRemoveLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4, BalanceDelta) {
        uint128 removedLiq =
            params.liquidityDelta < 0 ? SessionPriceMath.saturateUint128(uint256(-params.liquidityDelta)) : 0;
        _syncPoolLiquidityAndSectorDepth(key.toId(), 0, removedLiq);
        return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @inheritdoc IHooks
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        view
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        // Strict decode of non-empty hookData upfront so malformed payloads never fail open (fixes L-05)
        bool hasHookData = hookData.length > 0;
        SwapHookData memory hd;
        if (hasHookData) {
            hd = _decodeHookDataOrRevert(hookData);
        }

        (uint160 sqrtPriceX96, int24 currentTick,,) = poolManager.getSlot0(poolId);
        uint128 liveLiquidity = poolManager.getLiquidity(poolId);
        uint256 spotPriceWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            sqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );

        bool emergencyFlag = registry.isEmergencyOverride(poolId);
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, spotPriceWad);

        // 1. Exchange / Feed Safety Circuit Breakers
        if (registry.isPoolPaused(poolId) || snap.state == SessionState.CORPORATE_PAUSED) {
            _revertBlocked(SituationCode.CORPORATE_ACTION_HALT, emergencyFlag, spotPriceWad, snap.closePriceWad, 0);
        }
        if (snap.state == SessionState.ORACLE_STALE || snap.closePriceWad == 0) {
            _revertBlocked(SituationCode.ORACLE_FEED_STALE, emergencyFlag, spotPriceWad, snap.closePriceWad, 0);
        }
        if (snap.state == SessionState.REOPEN_AWAITING_FEED) {
            _revertBlocked(
                SituationCode.REOPEN_AWAITING_FIRST_PRINT,
                emergencyFlag,
                spotPriceWad,
                snap.closePriceWad,
                snap.sessionOpenTimestamp
            );
        }

        // 2. Multi-tick + 2-pass net-of-fee post-swap estimation capped by flash-loan-proof EMA liquidity (C-01 & M-04)
        bool isBuyingStock = policy.isStockCurrency0 ? !params.zeroForOne : params.zeroForOne;
        uint128 maxUsableLiq = _effectiveUsableLiquidity(poolId, liveLiquidity);

        uint256 estPostSpotWad = _simulatePostSpotWad(
            poolId,
            key.tickSpacing,
            sqrtPriceX96,
            currentTick,
            liveLiquidity,
            maxUsableLiq,
            params,
            policy,
            policy.normalFeePips
        );

        // Standalone pools (`sectorId == 0`): re-evaluate one-way cross-chain witness at max(preSpot, estPostSpot) (MEDIUM-05)
        if (policy.sectorId == bytes32(0) && isBuyingStock && estPostSpotWad > spotPriceWad) {
            snap = oracleAdapter.evaluateSession(poolId, policy, estPostSpotWad);
        }

        (uint24 dynamicFee, uint256 predictedFairPriceWad,) =
            _evaluateContinuousFee(poolId, policy, snap, spotPriceWad, estPostSpotWad, isBuyingStock);

        // Second fixed-point pass for ExactInput (`amountSpecified < 0`) so net-of-fee swap impact is exact (M-04 / HIGH-02)
        if (params.amountSpecified < 0 && dynamicFee != policy.normalFeePips) {
            estPostSpotWad = _simulatePostSpotWad(
                poolId,
                key.tickSpacing,
                sqrtPriceX96,
                currentTick,
                liveLiquidity,
                maxUsableLiq,
                params,
                policy,
                dynamicFee
            );
            if (policy.sectorId == bytes32(0) && isBuyingStock && estPostSpotWad > spotPriceWad) {
                snap = oracleAdapter.evaluateSession(poolId, policy, estPostSpotWad);
            }
            (dynamicFee, predictedFairPriceWad,) =
                _evaluateContinuousFee(poolId, policy, snap, spotPriceWad, estPostSpotWad, isBuyingStock);
        }

        // 3. Opt-In Wallet Max-Fee Guardrail enforced across ALL active swap states (fixes HIGH-03 / M-07)
        if (hasHookData && hd.enforceMaxFeeGuard && dynamicFee > hd.maxAcceptableFeePips) {
            uint40 resumeTs = snap.state == SessionState.REOPEN_DECAY
                ? snap.reopenAnchorTimestamp + uint40(policy.reopenDecaySeconds)
                : snap.nextReopenTimestamp;
            _revertBlocked(
                SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED,
                emergencyFlag,
                estPostSpotWad,
                predictedFairPriceWad,
                resumeTs
            );
        }

        uint24 feeOverride =
            LPFeeLibrary.isDynamicFee(key.fee) ? (dynamicFee | LPFeeLibrary.OVERRIDE_FEE_FLAG) : uint24(0);
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feeOverride);
    }

    /// @inheritdoc IHooks
    function afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) {
            return (IHooks.afterSwap.selector, 0);
        }

        oracleAdapter.syncAggregatorCheckpoint(poolId);

        (uint160 postSqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint128 postLiquidity = poolManager.getLiquidity(poolId);
        uint256 postSpotWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            postSqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );

        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, postSpotWad);
        bool isRegularLive = (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY);
        // Never ratchet EMA liquidity downward on swaps so temporary tick excursions outside concentrated LP ranges cannot zero EMA depth (fixes R2-M-01)
        _updatePoolLiquidityCheckpoint(poolId, postLiquidity, isRegularLive, 0, 0);

        if (snap.closePriceWad > 0) {
            bool isOffHours = (snap.state == SessionState.CLOSED || snap.state == SessionState.EXTENDED_HOURS);
            int256 postLogRetWad = _safeLogRatioWad(postSpotWad, snap.closePriceWad);

            uint256 activeTvlUsdWad = SessionPriceMath.virtualActiveTvlUsdWad(
                postLiquidity, policy.stockDecimals, policy.quoteDecimals, snap.closePriceWad
            );
            sectorRegistry.commitPostSwapObservation(
                policy.sectorId, poolId, snap.lastRegularCloseAt, isOffHours, postLogRetWad, activeTvlUsdWad
            );
        }

        return (IHooks.afterSwap.selector, 0);
    }

    /// @notice Read-only telemetry for wallets, routers, lending protocols, and dashboards
    function previewSessionState(PoolKey calldata key)
        external
        view
        returns (
            SessionSnapshot memory snapshot,
            uint256 spotPriceWad,
            uint256 predictedFairPriceWad,
            int256 standardizedZScoreWad,
            uint24 activeBuyFeePips,
            uint24 activeSellFeePips
        )
    {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        spotPriceWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            sqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );
        snapshot = oracleAdapter.evaluateSession(poolId, policy, spotPriceWad);
        (activeBuyFeePips, predictedFairPriceWad, standardizedZScoreWad) =
            _evaluateContinuousFee(poolId, policy, snapshot, spotPriceWad, spotPriceWad, true);
        (activeSellFeePips,,) = _evaluateContinuousFee(poolId, policy, snapshot, spotPriceWad, spotPriceWad, false);
    }

    // -------------------------------------------------------------------------
    // Internal Continuous Fee & Liquidity EMA Helpers
    // -------------------------------------------------------------------------

    function _simulatePostSpotWad(
        PoolId poolId,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        int24 currentTick,
        uint128 liveLiquidity,
        uint128 maxUsableLiq,
        SwapParams calldata params,
        SessionPolicy memory policy,
        uint24 feePips
    ) private view returns (uint256) {
        uint160 estPostSqrtX96 = SessionPriceMath.simulateMultiTickPostSqrtPriceX96(
            poolManager,
            poolId,
            tickSpacing,
            sqrtPriceX96,
            currentTick,
            liveLiquidity,
            maxUsableLiq,
            params.zeroForOne,
            params.amountSpecified,
            params.sqrtPriceLimitX96,
            feePips
        );
        return SessionPriceMath.sqrtPriceX96ToPriceWad(
            estPostSqrtX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );
    }

    function _evaluateContinuousFee(
        PoolId poolId,
        SessionPolicy memory policy,
        SessionSnapshot memory snap,
        uint256 preSpotWad,
        uint256 postSpotWad,
        bool isBuyingStock
    ) internal view returns (uint24 feePips, uint256 predictedFairPriceWad, int256 zPostWad) {
        if (snap.state == SessionState.REGULAR_OPEN) {
            return (policy.normalFeePips, snap.closePriceWad, 0);
        }

        // Clamp zero spot floor to 1 wei ($10^{-18}) so catastrophic dumps pay maxSurgeFeePips, never normalFeePips (fixes H-02)
        uint256 safePreSpot = preSpotWad == 0 ? 1 : preSpotWad;
        uint256 safePostSpot = postSpotWad == 0 ? 1 : postSpotWad;

        if (snap.state == SessionState.REOPEN_DECAY) {
            uint256 liveClose = snap.closePriceWad;
            if (liveClose == 0) return (policy.normalFeePips, 0, 0);

            // Gap- and direction-aware LVR Dutch-auction reopen fee (fixes HIGH-04 Part 2):
            // 1. Evaluates initial dislocation |rPreOpen| against the live Monday NYSE print so gaps >2% scale above reopenMaxFeePips;
            // 2. Decays continuously to normalFeePips over reopenDecaySeconds (capturing opening LVR as LP fees);
            // 3. Floors at the directional continuous curve for any trade pushing price AWAY from liveClose.
            int256 rPreOpen = _safeLogRatioWad(preSpotWad, liveClose);
            int256 rPostOpen = _safeLogRatioWad(postSpotWad, liveClose);
            uint256 openSig = uint256(policy.lendingHaircutBps > 0 ? policy.lendingHaircutBps : 500) * 1e14;
            int256 sOpen = isBuyingStock ? int256(1) : int256(-1);

            uint256 absPreOpen = rPreOpen >= 0 ? uint256(rPreOpen) : uint256(-rPreOpen);
            int256 uGapMag = int256((absPreOpen * WAD) / openSig);
            uint24 gapSurgeStart = ContinuousCurveMath.computeContinuousPathFeePips(policy, 0, uGapMag, 0);
            uint24 auctionCeiling = policy.reopenMaxFeePips > gapSurgeStart ? policy.reopenMaxFeePips : gapSurgeStart;

            uint40 anchor = snap.reopenAnchorTimestamp;
            uint256 elapsed = block.timestamp > anchor ? block.timestamp - anchor : 0;
            uint24 auctionDecayFee = policy.normalFeePips;
            if (elapsed < policy.reopenDecaySeconds && auctionCeiling > policy.normalFeePips) {
                uint256 remaining = policy.reopenDecaySeconds - elapsed;
                uint256 extra = FullMath.mulDiv(
                    uint256(auctionCeiling - policy.normalFeePips), remaining, policy.reopenDecaySeconds
                );
                auctionDecayFee = uint24(policy.normalFeePips + extra);
            }

            int256 uPreOpen = (sOpen * rPreOpen * IWAD) / int256(openSig);
            int256 uPostOpen = (sOpen * rPostOpen * IWAD) / int256(openSig);
            if (uPreOpen < 0) uPreOpen = 0;
            if (uPostOpen < 0) uPostOpen = 0;
            uint24 divergeOpenFee = ContinuousCurveMath.computeContinuousPathFeePips(policy, uPreOpen, uPostOpen, 0);

            uint24 maxOpenFee = auctionDecayFee > divergeOpenFee ? auctionDecayFee : divergeOpenFee;
            return (maxOpenFee, liveClose, (rPostOpen * IWAD) / int256(openSig));
        }

        // Off-Hours (`CLOSED` or `EXTENDED_HOURS`) Unified Continuous Peer-Correlation Curve (0.00 bps boundary jump — fixes MEDIUM-01)
        uint256 anchorRefWad = policy.sectorId != bytes32(0) ? snap.closePriceWad : snap.effectiveRefPriceWad;
        if (anchorRefWad == 0) {
            return (policy.normalFeePips, 0, 0);
        }

        int256 rPreWad = _safeLogRatioWad(preSpotWad, anchorRefWad);
        int256 rPostWad = _safeLogRatioWad(postSpotWad, anchorRefWad);

        (int256 hatPreWad, int256 hatPostWad, int256 peerOnlyHatWad, uint256 sigmaScaleWad) = sectorRegistry
            .evaluatePeerPrediction(
            policy.sectorId, poolId, snap.lastRegularCloseAt, policy.lendingHaircutBps, rPreWad, rPostWad
        );
        if (sigmaScaleWad == 0) sigmaScaleWad = 0.05e18;

        int256 zPreWad = ((rPreWad - hatPreWad) * IWAD) / int256(sigmaScaleWad);
        zPostWad = ((rPostWad - hatPostWad) * IWAD) / int256(sigmaScaleWad);

        int256 sDir = isBuyingStock ? int256(1) : int256(-1);
        int256 uPreWad = sDir * zPreWad;
        int256 uPostWad = sDir * zPostWad;

        // Prevent uncompensated catch-up LVR subsidy below normalFeePips when pushing inventory AWAY from close anchor (fixes HIGH-04 Part 1)
        uint256 absRPre = rPreWad >= 0 ? uint256(rPreWad) : uint256(-rPreWad);
        uint256 absRPost = rPostWad >= 0 ? uint256(rPostWad) : uint256(-rPostWad);
        bool isConvergingToCloseAnchor = (sDir * rPreWad < 0) && (rPostWad == rPreWad || absRPost < absRPre);
        if (!isConvergingToCloseAnchor) {
            if (uPreWad < 0) uPreWad = 0;
            if (uPostWad < 0) uPostWad = 0;
        }

        feePips = ContinuousCurveMath.computeContinuousPathFeePips(policy, uPreWad, uPostWad, peerOnlyHatWad);

        int256 clampedHat = hatPostWad > 5e18 ? int256(5e18) : (hatPostWad < -5e18 ? int256(-5e18) : hatPostWad);
        predictedFairPriceWad = FullMath.mulDiv(anchorRefWad, ContinuousCurveMath.expWad(clampedHat), WAD);
    }

    function _syncPoolLiquidityAndSectorDepth(PoolId poolId, uint128 addedLiq, uint128 removedLiq) internal {
        uint128 postLiq = poolManager.getLiquidity(poolId);
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) {
            _updatePoolLiquidityCheckpoint(poolId, postLiq, false, addedLiq, removedLiq);
            return;
        }

        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, 0);
        bool isRegularLive = (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY);
        uint128 netRealRemovedLiq = _updatePoolLiquidityCheckpoint(poolId, postLiq, isRegularLive, addedLiq, removedLiq);

        if (policy.sectorId != bytes32(0) && snap.closePriceWad > 0) {
            uint256 activeTvlUsdWad = SessionPriceMath.virtualActiveTvlUsdWad(
                postLiq, policy.stockDecimals, policy.quoteDecimals, snap.closePriceWad
            );
            uint256 netRealRemovedUsdWad = netRealRemovedLiq > 0
                ? SessionPriceMath.virtualActiveTvlUsdWad(
                    netRealRemovedLiq, policy.stockDecimals, policy.quoteDecimals, snap.closePriceWad
                )
                : 0;
            sectorRegistry.commitPostLiquidityDepth(policy.sectorId, poolId, activeTvlUsdWad, netRealRemovedUsdWad);
        }
    }

    function _updatePoolLiquidityCheckpoint(
        PoolId poolId,
        uint128 newSpotLiq,
        bool isRegularLive,
        uint128 addedLiq,
        uint128 removedLiq
    ) internal returns (uint128 netRealRemovedLiq) {
        LiquidityCheckpoint storage chk = poolLiquidityCheckpoints[poolId];
        uint40 now40 = uint40(block.timestamp);

        if (addedLiq > 0) {
            chk.sameTsAddedLiq = (chk.lastAddTs == now40)
                ? SessionPriceMath.saturateUint128(uint256(chk.sameTsAddedLiq) + uint256(addedLiq))
                : addedLiq;
            chk.lastAddTs = now40;
        }

        if (removedLiq > 0) {
            uint128 sameTs = (chk.lastAddTs == now40) ? chk.sameTsAddedLiq : 0;
            if (removedLiq > sameTs) {
                netRealRemovedLiq = removedLiq - sameTs;
                if (sameTs > 0) chk.sameTsAddedLiq = 0;
            } else {
                chk.sameTsAddedLiq = sameTs - removedLiq;
                netRealRemovedLiq = 0;
            }
        }

        if (chk.updatedAt == 0) {
            chk.emaLiquidity = isRegularLive ? newSpotLiq : 0;
            chk.lastSpotLiquidity = newSpotLiq;
            chk.updatedAt = now40;
            return netRealRemovedLiq;
        }

        uint128 curEma = _computeLiveEmaLiquidity(chk);
        // Ratchet EMA downward ONLY by net cross-block LP withdrawals (immune to both C-02 flash-LP and R2-M-01 out-of-range swap griefing)
        if (netRealRemovedLiq > 0 && newSpotLiq < curEma) {
            uint128 minAllowedEma = curEma > netRealRemovedLiq ? (curEma - netRealRemovedLiq) : 0;
            curEma = newSpotLiq > minAllowedEma ? newSpotLiq : minAllowedEma;
        }
        chk.emaLiquidity = curEma;
        chk.lastSpotLiquidity = newSpotLiq;
        chk.updatedAt = now40;
    }

    function _effectiveUsableLiquidity(PoolId poolId, uint128 liveLiq) internal view returns (uint128) {
        LiquidityCheckpoint memory chk = poolLiquidityCheckpoints[poolId];
        if (chk.updatedAt == 0) return 0;
        uint128 emaLiq = _computeLiveEmaLiquidity(chk);
        uint128 cap = chk.lastSpotLiquidity < emaLiq ? chk.lastSpotLiquidity : emaLiq;
        return liveLiq < cap ? liveLiq : cap;
    }

    function _computeLiveEmaLiquidity(LiquidityCheckpoint memory chk) internal view returns (uint128) {
        if (chk.updatedAt == 0 || block.timestamp <= chk.updatedAt) return chk.emaLiquidity;
        uint256 dt = block.timestamp - chk.updatedAt;
        int256 negRatioWad = -int256(FullMath.mulDiv(dt, WAD, LIQ_EMA_TAU_SECONDS));
        uint256 decayWad = ContinuousCurveMath.expWad(negRatioWad);
        uint256 alphaWad = WAD - decayWad;
        if (chk.lastSpotLiquidity >= chk.emaLiquidity) {
            uint256 addPart = FullMath.mulDiv(uint256(chk.lastSpotLiquidity - chk.emaLiquidity), alphaWad, WAD);
            uint256 next = uint256(chk.emaLiquidity) + addPart;
            return next > type(uint128).max ? type(uint128).max : uint128(next);
        } else {
            uint256 subPart = FullMath.mulDiv(uint256(chk.emaLiquidity - chk.lastSpotLiquidity), alphaWad, WAD);
            return uint128(uint256(chk.emaLiquidity) - subPart);
        }
    }

    function _safeLogRatioWad(uint256 spotWad, uint256 refWad) internal pure returns (int256) {
        uint256 safeSpot = spotWad == 0 ? 1 : spotWad;
        uint256 ratioWad = FullMath.mulDiv(safeSpot, WAD, refWad);
        if (ratioWad == 0) ratioWad = 1;
        return ContinuousCurveMath.lnWad(ratioWad);
    }

    function _revertBlocked(
        SituationCode code,
        bool emergencyFlag,
        uint256 currentWad,
        uint256 boundWad,
        uint40 resumeTs
    ) internal pure {
        revert SessionPolicyBlocked(
            uint8(code),
            emergencyFlag,
            SessionPriceMath.saturateUint128(currentWad),
            SessionPriceMath.saturateUint128(boundWad),
            resumeTs
        );
    }

    function _decodeHookDataOrRevert(bytes calldata hookData) internal pure returns (SwapHookData memory hd) {
        if (hookData.length != 64) revert InvalidSwapHookData();
        uint256 w0;
        uint256 w1;
        assembly ("memory-safe") {
            w0 := calldataload(hookData.offset)
            w1 := calldataload(add(hookData.offset, 32))
        }
        if (w0 > 1 || w1 > 1_000_000) revert InvalidSwapHookData();
        hd.enforceMaxFeeGuard = (w0 == 1);
        hd.maxAcceptableFeePips = uint24(w1);
    }

    // Unused IHooks stubs
    function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
        revert HookCallbackNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookCallbackNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookCallbackNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookCallbackNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert HookCallbackNotImplemented();
    }
}
