// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {SafeCast} from "v4-core/libraries/SafeCast.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";

import {ISessionTypes} from "./interfaces/ISessionTypes.sol";
import {SessionPriceMath} from "./libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "./TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "./oracle/SessionOracleAdapter.sol";
import {EscrowSettlementVault} from "./EscrowSettlementVault.sol";

/// @title SessionAwarePricingHook
/// @notice Audited V2.1 Reference Uniswap v4 Hook Standard for Session-Aware RWA Pricing (#26297).
/// @dev Security remediations included:
///      - SC-C02: Optional `lockForBuyerProtection` escrows purchased stock shares via `afterSwapReturnDelta`
///        into `EscrowSettlementVault` so Sybil multi-wallet cycling & Monday flash loans are impossible.
///      - SC-C03: Uses `SafeCast` & `SessionPriceMath.saturateUint128` everywhere; zero `uint128` wrap-arounds.
///      - SC-H01: Tracks `preSpotPriceWad` in EIP-1153 transient storage to block single-swap cross-threshold
///        oversell-and-buyback escrow evasion.
///      - SC-H02: Blocks same-block JIT LP add/remove, settles epochs strictly against persisted 09:30 ET
///        reopen prints, defers `donate()` until spot converges near fair value, and exposes `flushPendingLpReserve`.
///      - SC-H04: Consumes unified `snap.reopenAnchorTimestamp` and auto-syncs `AggregatorV3` checkpoints.
///      - SC-H05 & XL-I01: Non-reverting assembly `SwapHookData` parser + mandatory explicit non-router
///        `beneficiary` whenever funds or shares enter `EscrowSettlementVault`.
///      - SC-M04 & SC-M05: Post-impact fee estimation + `L / sqrtP` virtual stock reserve (ERC-6909 spoof-proof).
contract SessionAwarePricingHook is IHooks, ISessionTypes {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using Hooks for IHooks;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 public constant MIN_LP_DWELL_SECONDS = 15 minutes;
    bytes32 internal constant PRE_SPOT_TSLOT_SEED = keccak256("SessionAwarePricingHook.preSpotWad");

    IPoolManager public immutable poolManager;
    TimelockedPolicyRegistry public immutable registry;
    SessionOracleAdapter public immutable oracleAdapter;
    EscrowSettlementVault public immutable escrowVault;

    // Position-scoped anti-JIT dwell tracking (fixes R2-M02: no shared PositionManager collateral damage)
    mapping(bytes32 => uint40) public positionLastAddedAt;

    error OnlyPoolManager();
    error HookCallbackNotImplemented();
    error EpochNotReadyToSettle();
    error SpotNotConvergedForLpFlush();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        TimelockedPolicyRegistry _registry,
        SessionOracleAdapter _oracleAdapter,
        EscrowSettlementVault _escrowVault,
        bool validateAddressBits
    ) {
        poolManager = _poolManager;
        registry = _registry;
        oracleAdapter = _oracleAdapter;
        escrowVault = _escrowVault;

        if (validateAddressBits) {
            Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
        }
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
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
        if (LPFeeLibrary.isDynamicFee(key.fee)) {
            SessionPolicy memory policy = registry.getPolicy(key.toId());
            uint24 initFee = policy.enabled ? policy.normalFeePips : 3000;
            poolManager.updateDynamicLPFee(key, initFee);
        }
        return IHooks.afterInitialize.selector;
    }

    /// @inheritdoc IHooks
    function beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4) {
        bytes32 posKey = keccak256(abi.encode(key.toId(), sender, params.tickLower, params.tickUpper, params.salt));
        positionLastAddedAt[posKey] = uint40(block.timestamp);
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @inheritdoc IHooks
    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) external view override onlyPoolManager returns (bytes4) {
        PoolId poolId = key.toId();
        bytes32 posKey = keccak256(abi.encode(poolId, sender, params.tickLower, params.tickUpper, params.salt));
        uint40 addedAt = positionLastAddedAt[posKey];
        if (addedAt > 0 && block.timestamp < uint256(addedAt) + MIN_LP_DWELL_SECONDS) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.SAME_BLOCK_JIT_LIQUIDITY_BLOCKED),
                registry.isEmergencyOverride(poolId),
                0,
                0,
                addedAt + uint40(MIN_LP_DWELL_SECONDS)
            );
        }
        return IHooks.beforeRemoveLiquidity.selector;
    }

    /// @inheritdoc IHooks
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint128 liquidity = poolManager.getLiquidity(poolId);
        uint256 spotPriceWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            sqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );

        // Cache pre-swap spot price in EIP-1153 transient storage to detect cross-threshold oversells (SC-H01)
        _tstorePreSpot(poolId, spotPriceWad);

        bool emergencyFlag = registry.isEmergencyOverride(poolId);
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, spotPriceWad);

        // 1. Hard safety halts (Pause / Corporate Action / Broken Feed / Reopen Pre-Print Gate)
        //    Note: pass resumeTimestamp = 0 on unscheduled halts/stale feeds so wallets display "Pending announcement" (XL-L02)
        if (registry.isPoolPaused(poolId) || snap.state == SessionState.CORPORATE_PAUSED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.CORPORATE_ACTION_HALT),
                emergencyFlag,
                SessionPriceMath.saturateUint128(spotPriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (snap.state == SessionState.ORACLE_STALE) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.ORACLE_FEED_STALE),
                emergencyFlag,
                SessionPriceMath.saturateUint128(spotPriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                0
            );
        }
        if (snap.state == SessionState.REOPEN_AWAITING_FEED) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.REOPEN_AWAITING_FIRST_PRINT),
                emergencyFlag,
                SessionPriceMath.saturateUint128(spotPriceWad),
                SessionPriceMath.saturateUint128(snap.closePriceWad),
                snap.sessionOpenTimestamp
            );
        }

        // Estimate post-swap spot price symmetrically (max absolute deviation from ref — fixes R2-L02)
        uint160 estPostSqrtX96 =
            SessionPriceMath.estimatePostSqrtPriceX96(sqrtPriceX96, liquidity, params.zeroForOne, params.amountSpecified);
        uint256 estPostSpotWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            estPostSqrtX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );
        uint256 refForDist = snap.effectiveRefPriceWad;
        uint256 preDist = spotPriceWad > refForDist ? spotPriceWad - refForDist : refForDist - spotPriceWad;
        uint256 postDist = estPostSpotWad > refForDist ? estPostSpotWad - refForDist : refForDist - estPostSpotWad;
        uint256 feeEvalSpotWad = postDist > preDist ? estPostSpotWad : spotPriceWad;

        // 2. Retail Soft Guardrail when buying into an already-elevated off-hours pool
        bool isBuyingStock = policy.isStockCurrency0 ? !params.zeroForOne : params.zeroForOne;
        if (snap.state == SessionState.CLOSED || snap.state == SessionState.EXTENDED_HOURS) {
            uint256 bandBps = snap.state == SessionState.EXTENDED_HOURS ? policy.extendedBandBps : policy.safeBandBps;
            uint256 safeCeilingWad = FullMath.mulDiv(snap.effectiveRefPriceWad, BPS + bandBps, BPS);

            if (isBuyingStock && spotPriceWad > safeCeilingWad) {
                (SwapHookData memory hd,) = _tryDecodeHookData(hookData, sender);
                if (!hd.confirmOffHoursPremium) {
                    revert SessionPolicyBlocked(
                        uint8(SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM),
                        emergencyFlag,
                        SessionPriceMath.saturateUint128(spotPriceWad),
                        SessionPriceMath.saturateUint128(safeCeilingWad),
                        snap.nextReopenTimestamp
                    );
                }
            }
        }

        // 3. Dynamic LP Fee computation (Regular vs Reopen Decay vs Off-Hours Deviation+Inventory Surge)
        uint24 dynamicFee = _computeSwapFee(policy, snap, sqrtPriceX96, liquidity, feeEvalSpotWad);
        uint24 feeOverride =
            LPFeeLibrary.isDynamicFee(key.fee) ? (dynamicFee | LPFeeLibrary.OVERRIDE_FEE_FLAG) : uint24(0);

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feeOverride);
    }

    /// @inheritdoc IHooks
    function afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata hookData
    ) external override onlyPoolManager returns (bytes4, int128) {
        PoolId poolId = key.toId();
        uint256 preSpotPriceWad = _tloadAndClearPreSpot(poolId);

        SessionPolicy memory policy = registry.getPolicy(poolId);
        if (!policy.enabled) {
            return (IHooks.afterSwap.selector, 0);
        }

        // Keep AggregatorV3 close & reopen checkpoints synced during regular hours (SC-H04)
        oracleAdapter.syncAggregatorCheckpoint(poolId);

        (uint160 postSqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint256 postSpotPriceWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            postSqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );

        uint256 maxObservedSpot = preSpotPriceWad > postSpotPriceWad ? preSpotPriceWad : postSpotPriceWad;
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, maxObservedSpot);
        if (snap.state != SessionState.CLOSED && snap.state != SessionState.EXTENDED_HOURS) {
            return (IHooks.afterSwap.selector, 0);
        }

        uint256 bandBps = snap.state == SessionState.EXTENDED_HOURS ? policy.extendedBandBps : policy.safeBandBps;
        uint256 safeCeilingWad = FullMath.mulDiv(snap.effectiveRefPriceWad, BPS + bandBps, BPS);
        (SwapHookData memory hd, bool hasExplicitBeneficiary) = _tryDecodeHookData(hookData, sender);
        bool isBuyingStock = policy.isStockCurrency0 ? !params.zeroForOne : params.zeroForOne;

        if (isBuyingStock) {
            return _handleOffHoursBuy(
                sender,
                poolId,
                key,
                params,
                policy,
                snap,
                delta,
                hd,
                hasExplicitBeneficiary,
                safeCeilingWad,
                postSpotPriceWad
            );
        } else {
            return _handleOffHoursSell(
                sender,
                poolId,
                key,
                params,
                policy,
                snap,
                delta,
                hd,
                hasExplicitBeneficiary,
                safeCeilingWad,
                preSpotPriceWad,
                postSpotPriceWad
            );
        }
    }

    /// @notice Settles an off-hours escrow epoch strictly against its persisted 09:30 ET reopen print (SC-H02)
    function settleCompletedOffHoursEpoch(PoolKey calldata key, uint64 epochId) external {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        (bool initialized, bool settled, uint40 targetReopenUtc,,,,,,) = escrowVault.getEpochSummary(poolId, epochId);
        if (!initialized || settled) revert EpochNotReadyToSettle();

        uint256 verifiedReopenWad = oracleAdapter.getOrLatchVerifiedReopenPrint(poolId, policy, targetReopenUtc);
        if (verifiedReopenWad == 0) revert EpochNotReadyToSettle();

        // Always queue LP slashed share for time-dripped streaming over `RESERVE_STREAM_DURATION` (10 min)
        // to defeat both same-block and cross-block 1-tick JIT LP sniping without 1-wei front-run DoS (R2-M02)
        escrowVault.settleEpoch(key, epochId, verifiedReopenWad, false);
    }

    /// @notice Streams matured portion of `pendingLpReserveRaw` to active LPs once spot is near fair value
    function flushPendingLpReserve(PoolKey calldata key) external returns (uint256 donatedRaw) {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint256 spotWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            sqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, policy, spotWad);
        if (!_isSpotNearFairPrice(spotWad, snap.effectiveRefPriceWad, policy.safeBandBps)) {
            revert SpotNotConvergedForLpFlush();
        }

        return escrowVault.flushPendingLpReserve(key, !policy.isStockCurrency0);
    }

    /// @notice View helper for wallets & aggregators to inspect live session bounds and active surge fee
    function previewSessionState(PoolKey calldata key)
        external
        view
        returns (
            SessionSnapshot memory snapshot,
            uint256 spotPriceWad,
            uint256 safeCeilingWad,
            uint24 activeLpFeePips,
            uint64 activeEscrowEpoch
        )
    {
        PoolId poolId = key.toId();
        SessionPolicy memory policy = registry.getPolicy(poolId);
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint128 liquidity = poolManager.getLiquidity(poolId);
        spotPriceWad = SessionPriceMath.sqrtPriceX96ToPriceWad(
            sqrtPriceX96, policy.isStockCurrency0, policy.stockDecimals, policy.quoteDecimals
        );
        snapshot = oracleAdapter.evaluateSession(poolId, policy, spotPriceWad);
        uint256 bandBps = snapshot.state == SessionState.EXTENDED_HOURS ? policy.extendedBandBps : policy.safeBandBps;
        safeCeilingWad = FullMath.mulDiv(snapshot.effectiveRefPriceWad, BPS + bandBps, BPS);
        activeLpFeePips = _computeSwapFee(policy, snapshot, sqrtPriceX96, liquidity, spotPriceWad);
        activeEscrowEpoch = escrowVault.activeEpochId(poolId);
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    function _handleOffHoursBuy(
        address sender,
        PoolId poolId,
        PoolKey calldata key,
        SwapParams calldata params,
        SessionPolicy memory policy,
        SessionSnapshot memory snap,
        BalanceDelta delta,
        SwapHookData memory hd,
        bool hasExplicitBeneficiary,
        uint256 safeCeilingWad,
        uint256 postSpotPriceWad
    ) internal returns (bytes4, int128) {
        (uint256 stockBoughtRaw, uint256 quotePaidRaw) = _extractBuyAmounts(delta, policy.isStockCurrency0);
        uint256 execPriceWad =
            SessionPriceMath.realizedPriceWad(stockBoughtRaw, quotePaidRaw, policy.stockDecimals, policy.quoteDecimals);

        bool emergency = registry.isEmergencyOverride(poolId);

        if ((execPriceWad > safeCeilingWad || postSpotPriceWad > safeCeilingWad) && !hd.confirmOffHoursPremium) {
            uint256 displayPx = postSpotPriceWad > execPriceWad ? postSpotPriceWad : execPriceWad;
            revert SessionPolicyBlocked(
                uint8(SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM),
                emergency,
                SessionPriceMath.saturateUint128(displayPx),
                SessionPriceMath.saturateUint128(safeCeilingWad),
                snap.nextReopenTimestamp
            );
        }

        // Optional locked-share buyer protection (fixes SC-C02 Sybil cycling & flash-loan bypass)
        if (hd.lockForBuyerProtection && execPriceWad > safeCeilingWad && stockBoughtRaw > 0) {
            if (!hasExplicitBeneficiary || hd.beneficiary == sender) {
                revert SessionPolicyBlocked(
                    uint8(SituationCode.OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED),
                    emergency,
                    SessionPriceMath.saturateUint128(execPriceWad),
                    SessionPriceMath.saturateUint128(safeCeilingWad),
                    snap.nextReopenTimestamp
                );
            }
            if (params.amountSpecified > 0) {
                revert SessionPolicyBlocked(
                    uint8(SituationCode.EXACT_OUTPUT_IN_ESCROW_ZONE),
                    emergency,
                    SessionPriceMath.saturateUint128(execPriceWad),
                    SessionPriceMath.saturateUint128(safeCeilingWad),
                    snap.nextReopenTimestamp
                );
            }

            Currency stockCurr = policy.isStockCurrency0 ? key.currency0 : key.currency1;
            Currency quoteCurr = policy.isStockCurrency0 ? key.currency1 : key.currency0;

            // Lock purchased stock tokens in EscrowSettlementVault until Monday settlement (or voluntary early exit)
            poolManager.take(stockCurr, address(escrowVault), stockBoughtRaw);

            escrowVault.recordBuyerProtection(
                poolId,
                snap.nextReopenTimestamp,
                hd.beneficiary,
                stockCurr,
                quoteCurr,
                !policy.isStockCurrency0,
                policy.stockDecimals,
                policy.quoteDecimals,
                stockBoughtRaw,
                snap.closePriceWad,
                safeCeilingWad,
                execPriceWad
            );

            return (IHooks.afterSwap.selector, SafeCast.toInt128(int256(stockBoughtRaw)));
        }

        return (IHooks.afterSwap.selector, 0);
    }

    function _handleOffHoursSell(
        address sender,
        PoolId poolId,
        PoolKey calldata key,
        SwapParams calldata params,
        SessionPolicy memory policy,
        SessionSnapshot memory snap,
        BalanceDelta delta,
        SwapHookData memory hd,
        bool hasExplicitBeneficiary,
        uint256 safeCeilingWad,
        uint256 preSpotPriceWad,
        uint256 postSpotPriceWad
    ) internal returns (bytes4, int128) {
        (uint256 stockSoldRaw, uint256 quoteOutRaw) = _extractSellAmounts(delta, policy.isStockCurrency0);
        if (stockSoldRaw == 0 || quoteOutRaw == 0) {
            return (IHooks.afterSwap.selector, 0);
        }

        bool emergency = registry.isEmergencyOverride(poolId);

        // Block single-swap cross-threshold oversell-and-buyback tax evasion (SC-H01), allowing +1 bps (0.01%)
        // split tolerance on `preSpotPriceWad` so 2-step `sqrtPriceLimitX96` splits never hit 1-wei float friction (R2-L02).
        uint256 splitToleranceCeiling = FullMath.mulDiv(safeCeilingWad, BPS + 1, BPS);
        if (preSpotPriceWad > splitToleranceCeiling && postSpotPriceWad < safeCeilingWad) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED),
                emergency,
                SessionPriceMath.saturateUint128(preSpotPriceWad),
                SessionPriceMath.saturateUint128(safeCeilingWad),
                snap.nextReopenTimestamp
            );
        }

        uint256 execPriceWad =
            SessionPriceMath.realizedPriceWad(stockSoldRaw, quoteOutRaw, policy.stockDecimals, policy.quoteDecimals);

        if (execPriceWad <= safeCeilingWad) {
            return (IHooks.afterSwap.selector, 0);
        }

        if (params.amountSpecified > 0) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.EXACT_OUTPUT_IN_ESCROW_ZONE),
                emergency,
                SessionPriceMath.saturateUint128(execPriceWad),
                SessionPriceMath.saturateUint128(safeCeilingWad),
                snap.nextReopenTimestamp
            );
        }

        uint256 stockSoldWad = SessionPriceMath.toWad(stockSoldRaw, policy.stockDecimals);
        uint256 ceilingQuoteWad = FullMath.mulDiv(stockSoldWad, safeCeilingWad, WAD);
        uint256 ceilingQuoteRaw = SessionPriceMath.fromWad(ceilingQuoteWad, policy.quoteDecimals);

        if (quoteOutRaw <= ceilingQuoteRaw) {
            return (IHooks.afterSwap.selector, 0);
        }

        uint256 excessQuoteRaw = quoteOutRaw - ceilingQuoteRaw;
        uint256 escrowQuoteRaw = FullMath.mulDiv(excessQuoteRaw, policy.sellerEscrowRatioBps, BPS);
        if (escrowQuoteRaw == 0) {
            return (IHooks.afterSwap.selector, 0);
        }

        // Prevent escrow receipt from ever being assigned to a stateless Router contract (SC-H05)
        if (!hasExplicitBeneficiary || hd.beneficiary == sender) {
            revert SessionPolicyBlocked(
                uint8(SituationCode.OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED),
                emergency,
                SessionPriceMath.saturateUint128(execPriceWad),
                SessionPriceMath.saturateUint128(safeCeilingWad),
                snap.nextReopenTimestamp
            );
        }

        Currency quoteCurr = policy.isStockCurrency0 ? key.currency1 : key.currency0;
        poolManager.take(quoteCurr, address(escrowVault), escrowQuoteRaw);

        escrowVault.recordSellerEscrow(
            poolId,
            snap.nextReopenTimestamp,
            hd.beneficiary,
            quoteCurr,
            !policy.isStockCurrency0,
            snap.closePriceWad,
            safeCeilingWad,
            execPriceWad,
            escrowQuoteRaw
        );

        return (IHooks.afterSwap.selector, SafeCast.toInt128(int256(escrowQuoteRaw)));
    }

    function _computeSwapFee(
        SessionPolicy memory policy,
        SessionSnapshot memory snap,
        uint160 sqrtPriceX96,
        uint128 liquidity,
        uint256 evalSpotPriceWad
    ) internal view returns (uint24) {
        if (snap.state == SessionState.REGULAR_OPEN) {
            return policy.normalFeePips;
        }

        if (snap.state == SessionState.REOPEN_DECAY) {
            uint40 anchor = snap.reopenAnchorTimestamp;
            uint256 elapsed = block.timestamp > anchor ? block.timestamp - anchor : 0;
            if (elapsed >= policy.reopenDecaySeconds || policy.reopenMaxFeePips <= policy.normalFeePips) {
                return policy.normalFeePips;
            }
            uint256 remaining = policy.reopenDecaySeconds - elapsed;
            uint256 extra =
                FullMath.mulDiv(policy.reopenMaxFeePips - policy.normalFeePips, remaining, policy.reopenDecaySeconds);
            return uint24(policy.normalFeePips + extra);
        }

        uint256 ref = snap.effectiveRefPriceWad;
        if (ref == 0) return policy.normalFeePips;

        uint256 diff = evalSpotPriceWad > ref ? evalSpotPriceWad - ref : ref - evalSpotPriceWad;
        uint256 devBps = FullMath.mulDiv(diff, BPS, ref);
        uint256 bandBps = snap.state == SessionState.EXTENDED_HOURS ? policy.extendedBandBps : policy.safeBandBps;

        uint256 surgeSpan = policy.maxSurgeFeePips - policy.normalFeePips;
        uint256 devFeeExtra = 0;
        if (devBps > bandBps) {
            uint256 excessBps = devBps - bandBps;
            if (excessBps >= 5000) {
                devFeeExtra = surgeSpan;
            } else {
                devFeeExtra = FullMath.mulDiv(surgeSpan, excessBps * excessBps, 5000 * 5000);
            }
        }

        // Pool-isolated virtual stock reserve `L / sqrtP` (immune to ERC-6909 Claim spoofing — SC-M05)
        uint256 invFeeExtra = 0;
        if (policy.initialStockReserve > 0 && liquidity > 0) {
            uint256 virtualStock =
                SessionPriceMath.virtualStockReserve(liquidity, sqrtPriceX96, policy.isStockCurrency0);
            uint256 halfReserve = uint256(policy.initialStockReserve) / 2;
            if (virtualStock < halfReserve) {
                uint256 depleted = halfReserve - virtualStock;
                invFeeExtra = FullMath.mulDiv(surgeSpan / 2, depleted, halfReserve);
            }
        }

        uint256 combined = uint256(policy.normalFeePips) + devFeeExtra + invFeeExtra;
        return uint24(combined > policy.maxSurgeFeePips ? policy.maxSurgeFeePips : combined);
    }

    function _isSpotNearFairPrice(uint256 spotWad, uint256 fairWad, uint16 safeBandBps)
        internal
        pure
        returns (bool)
    {
        if (fairWad == 0 || spotWad == 0) return false;
        uint256 diff = spotWad > fairWad ? spotWad - fairWad : fairWad - spotWad;
        uint256 maxAllowedDevBps = uint256(safeBandBps) * 2;
        return FullMath.mulDiv(diff, BPS, fairWad) <= maxAllowedDevBps;
    }

    function _extractBuyAmounts(BalanceDelta delta, bool isStockCurrency0)
        internal
        pure
        returns (uint256 stockBoughtRaw, uint256 quotePaidRaw)
    {
        int128 a0 = delta.amount0();
        int128 a1 = delta.amount1();
        if (isStockCurrency0) {
            stockBoughtRaw = a0 > 0 ? uint256(uint128(a0)) : 0;
            quotePaidRaw = a1 < 0 ? uint256(uint128(-a1)) : 0;
        } else {
            stockBoughtRaw = a1 > 0 ? uint256(uint128(a1)) : 0;
            quotePaidRaw = a0 < 0 ? uint256(uint128(-a0)) : 0;
        }
    }

    function _extractSellAmounts(BalanceDelta delta, bool isStockCurrency0)
        internal
        pure
        returns (uint256 stockSoldRaw, uint256 quoteOutRaw)
    {
        int128 a0 = delta.amount0();
        int128 a1 = delta.amount1();
        if (isStockCurrency0) {
            stockSoldRaw = a0 < 0 ? uint256(uint128(-a0)) : 0;
            quoteOutRaw = a1 > 0 ? uint256(uint128(a1)) : 0;
        } else {
            stockSoldRaw = a1 < 0 ? uint256(uint128(-a1)) : 0;
            quoteOutRaw = a0 > 0 ? uint256(uint128(a0)) : 0;
        }
    }

    /// @dev Non-reverting assembly decoder for 96-byte `SwapHookData(address,bool,bool)` (fixes XL-I01 & SC-H05)
    function _tryDecodeHookData(bytes calldata hookData, address fallbackSender)
        internal
        pure
        returns (SwapHookData memory hd, bool hasExplicitBeneficiary)
    {
        hd.beneficiary = fallbackSender;
        if (hookData.length == 96) {
            uint256 w0;
            uint256 w1;
            uint256 w2;
            assembly ("memory-safe") {
                w0 := calldataload(hookData.offset)
                w1 := calldataload(add(hookData.offset, 32))
                w2 := calldataload(add(hookData.offset, 64))
            }
            // Validate canonical ABI encoding (clean upper 96 bits of address, booleans in {0,1})
            if ((w0 >> 160) == 0 && w1 <= 1 && w2 <= 1) {
                address parsedAddr = address(uint160(w0));
                hd.confirmOffHoursPremium = (w1 == 1);
                hd.lockForBuyerProtection = (w2 == 1);
                if (parsedAddr != address(0)) {
                    hd.beneficiary = parsedAddr;
                    hasExplicitBeneficiary = true;
                }
            }
        }
    }

    function _tstorePreSpot(PoolId poolId, uint256 spotWad) internal {
        bytes32 slot = keccak256(abi.encode(PRE_SPOT_TSLOT_SEED, PoolId.unwrap(poolId)));
        assembly ("memory-safe") {
            tstore(slot, spotWad)
        }
    }

    function _tloadAndClearPreSpot(PoolId poolId) internal returns (uint256 spotWad) {
        bytes32 slot = keccak256(abi.encode(PRE_SPOT_TSLOT_SEED, PoolId.unwrap(poolId)));
        assembly ("memory-safe") {
            spotWad := tload(slot)
            tstore(slot, 0)
        }
    }

    // Unused IHooks stubs
    function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
        revert HookCallbackNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        revert HookCallbackNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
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
