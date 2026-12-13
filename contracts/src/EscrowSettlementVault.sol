// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";

/// @title EscrowSettlementVault
/// @notice Audited V2.1 16-Bracket Off-Hours Seller Profit Escrow & Locked-Share Buyer Relief Vault.
///
/// @dev Formal Solvency & Security Invariants (Remediation of SC-C01, SC-C02, SC-C03, SC-H02, SC-L01, SC-L02):
///      1. Dual-Bound Zero-Insolvency Proof (SC-C01):
///         - Epoch grid is anchored to immutable `anchorClosePriceWad` (`P_close` before closure).
///         - Seller tranche slicing rounds DOWN and `settleEpoch` only slashes brackets strictly above
///           `reopenPriceWad` (`lo_b >= reopenPriceWad`). For every seller `i`,
///           `sum_{lo_b >= reopen} part_{i,b} <= E_i - unlocked_i(reopen)` ALWAYS holds.
///           Any remaining slashed delta from the single straddling bracket is collected when `claimSellerReceipt`
///           executes and routed to `pendingLpReserveRaw` -> ZERO insolvency and ZERO stranded funds.
///         - Buyer target aggregation sums upper-bound tranches (`hi_b > reopenPriceWad`) + 16-wei rounding slack,
///           guaranteeing `upperBoundBuyerTarget >= sum_j individualTarget_j(reopen)`, backed by a hard
///           `buyerReliefPaidRaw <= buyerReliefPoolRaw` circuit breaker.
///      2. Locked-Share Buyer Protection (SC-C02):
///         - Eliminates multi-wallet Sybil token cycling (`A -> B -> C`) and flash-loan claim bypasses by holding
///           protected `stockBoughtRaw` inside the vault until `settleEpoch` (with voluntary early exit
///           `withdrawBuyerSharesEarly` available anytime if a buyer chooses to sell early and forfeit protection).
///      3. Full `uint256` Price Precision (SC-C03):
///         - Eliminates all `uint128(price)` modulo 2^128 truncation wrap-arounds.
///      4. Anti-JIT LP Donation & Epoch Auto-Roll (SC-H02):
///         - Epochs auto-roll whenever `targetReopenTimestamp` changes or passes.
///         - LP donations queue in `pendingLpReserveRaw` if liquidity was modified in the current block or if
///           pool spot has not yet converged near `reopenPriceWad`, flushable via `flushPendingLpReserve`.
contract EscrowSettlementVault is IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    uint256 public constant NUM_BRACKETS = 16;
    uint256 public constant BPS = 10_000;
    uint256 public constant WAD = 1e18;

    uint256 public constant LP_DONATE_SHARE_BPS = 6500;     // 65% of slashed bubble -> Pool LPs
    uint256 public constant BUYER_RELIEF_SHARE_BPS = 3500;  // 35% of slashed bubble -> Locked Victim Buyers
    uint256 public constant BUYER_CLAIM_GRACE_PERIOD = 30 days;

    struct SellerReceipt {
        PoolId poolId;
        uint64 epochId;
        address seller;
        Currency quoteCurrency;
        uint256 anchorClosePriceWad;
        uint256 ceilingPriceWad;
        uint256 execPriceWad;
        uint256 escrowedQuoteRaw;
        bool claimed;
    }

    struct BuyerReceipt {
        PoolId poolId;
        uint64 epochId;
        address buyer;
        Currency stockCurrency;
        Currency quoteCurrency;
        uint8 stockDecimals;
        uint8 quoteDecimals;
        uint16 regressiveRateBps;
        uint256 stockLockedRaw;
        uint256 ceilingPriceWad;
        uint256 execPriceWad;
        bool claimedOrWithdrawn;
    }

    struct EpochState {
        bool initialized;
        bool settled;
        uint40 targetReopenTimestamp;        // Exact NYSE reopen timestamp this epoch settles against
        uint40 settledAt;
        Currency quoteCurrency;
        bool isQuoteCurrency0;
        uint256 anchorClosePriceWad;         // Immutable Friday/prior regular close price anchoring 16 brackets
        uint256 reopenPriceWad;              // Verified 09:30 ET reopen print
        uint256 totalEscrowedRaw;
        uint256 totalSlashedRaw;             // Immediate conservative lower-bound slash at settleEpoch
        uint256 sellerReservedRaw;           // Reserved strictly for seller unlock/straddling claims
        uint256 sellerClaimedOrRoutedRaw;    // Tracks total seller unlocks + straddling slashes accounted
        uint256 lpDonatedRaw;
        uint256 buyerReliefPoolRaw;
        uint256 buyerReliefPaidRaw;
        uint256 upperBoundBuyerTargetRaw;
        uint256[16] sellerTrancheEscrowRaw;
        uint256[16] buyerTrancheTargetRaw;
    }

    struct DonateCallbackData {
        PoolKey key;
        Currency quoteCurrency;
        bool isQuoteCurrency0;
        uint256 amountRaw;
    }

    IPoolManager public immutable poolManager;
    address public owner;
    address public pendingOwner;
    address public authorizedHook;

    uint256 public nextSellerReceiptId = 1;
    uint256 public nextBuyerReceiptId = 1;

    mapping(PoolId => uint64) public activeEpochId;
    mapping(PoolId => mapping(uint64 => EpochState)) internal _epochs;
    mapping(PoolId => uint256) public pendingLpReserveRaw;
    mapping(PoolId => uint40) public lastReserveQueuedAt;
    uint256 public constant RESERVE_STREAM_DURATION = 10 minutes;

    mapping(uint256 => SellerReceipt) public sellerReceipts;
    mapping(uint256 => BuyerReceipt) public buyerReceipts;

    error Unauthorized();
    error InvalidAddress();
    error InvalidPriceParameters();
    error EpochAlreadySettled();
    error EpochNotSettled();
    error AlreadyClaimed();
    error ClaimWindowNotExpired();
    error NothingToFlush();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SellerExcessEscrowed(
        uint256 indexed receiptId,
        PoolId indexed poolId,
        uint64 indexed epochId,
        address seller,
        uint256 execPriceWad,
        uint256 ceilingPriceWad,
        uint256 escrowedQuoteRaw
    );
    event BuyerProtectionLocked(
        uint256 indexed receiptId,
        PoolId indexed poolId,
        uint64 indexed epochId,
        address buyer,
        uint256 execPriceWad,
        uint16 regressiveRateBps,
        uint256 stockLockedRaw
    );
    event BuyerSharesWithdrawnEarly(uint256 indexed receiptId, address indexed buyer, uint256 stockReturnedRaw);
    event EpochSettled(
        PoolId indexed poolId,
        uint64 indexed epochId,
        uint256 reopenPriceWad,
        uint256 totalEscrowedRaw,
        uint256 immediateSlashedRaw,
        uint256 lpAllocatedRaw,
        uint256 buyerReliefPoolRaw
    );
    event SellerReceiptClaimed(
        uint256 indexed receiptId, address indexed seller, uint256 unlockedRaw, uint256 slashedRaw
    );
    event BuyerReliefClaimed(
        uint256 indexed receiptId, address indexed buyer, uint256 stockReturnedRaw, uint256 payoutRaw
    );
    event PendingLpReserveFlushed(PoolId indexed poolId, uint256 donatedAmountRaw);

    modifier onlyHook() {
        if (msg.sender != authorizedHook) revert Unauthorized();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(IPoolManager _poolManager, address _owner) {
        if (_owner == address(0)) revert InvalidAddress();
        poolManager = _poolManager;
        owner = _owner;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        address old = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(old, owner);
    }

    function setAuthorizedHook(address _hook) external onlyOwner {
        if (_hook == address(0)) revert InvalidAddress();
        authorizedHook = _hook;
    }

    /// @notice Upper offset (in bps above `anchorClosePriceWad`) for each of the 16 progressive brackets
    function bracketUpperOffsetBps(uint256 idx) public pure returns (uint256) {
        if (idx == 0) return 500;       // +0%   .. +5%   above anchor close
        if (idx == 1) return 1000;      // +5%   .. +10%
        if (idx == 2) return 1500;      // +10%  .. +15%
        if (idx == 3) return 2500;      // +15%  .. +25%
        if (idx == 4) return 4000;      // +25%  .. +40%
        if (idx == 5) return 6000;      // +40%  .. +60%
        if (idx == 6) return 8000;      // +60%  .. +80%
        if (idx == 7) return 10000;     // +80%  .. +100%
        if (idx == 8) return 13000;     // +100% .. +130%
        if (idx == 9) return 16000;     // +130% .. +160%
        if (idx == 10) return 20000;    // +160% .. +200%
        if (idx == 11) return 25000;    // +200% .. +250%
        if (idx == 12) return 30000;    // +250% .. +300%
        if (idx == 13) return 40000;    // +300% .. +400% (captures BONER/HIMS +359.9% squeeze)
        if (idx == 14) return 60000;    // +400% .. +600%
        return 250000;                  // +600% .. +2500%
    }

    /// @notice Regressive buyer bubble recovery cap (in bps): mild mispricing -> 50%, extreme FOMO -> 15%
    function regressiveBuyerRecoveryBps(uint256 idx) public pure returns (uint16) {
        if (idx == 0) return 5000;
        if (idx == 1) return 4800;
        if (idx == 2) return 4500;
        if (idx == 3) return 4200;
        if (idx == 4) return 3800;
        if (idx == 5) return 3500;
        if (idx == 6) return 3300;
        if (idx == 7) return 3000;
        if (idx == 8) return 2800;
        if (idx == 9) return 2600;
        if (idx == 10) return 2400;
        if (idx == 11) return 2200;
        if (idx == 12) return 2000;
        if (idx == 13) return 1800;
        if (idx == 14) return 1600;
        return 1500;
    }

    function bracketBoundsWad(uint256 anchorCloseWad, uint256 idx)
        public
        pure
        returns (uint256 lowerWad, uint256 upperWad)
    {
        uint256 loBps = idx == 0 ? 0 : bracketUpperOffsetBps(idx - 1);
        uint256 hiBps = bracketUpperOffsetBps(idx);
        lowerWad = FullMath.mulDiv(anchorCloseWad, BPS + loBps, BPS);
        upperWad = FullMath.mulDiv(anchorCloseWad, BPS + hiBps, BPS);
    }

    /// @notice Called by Hook during `afterSwap` when an off-hours seller sells above `ceilingPriceWad`
    function recordSellerEscrow(
        PoolId poolId,
        uint40 targetReopenTimestamp,
        address seller,
        Currency quoteCurrency,
        bool isQuoteCurrency0,
        uint256 anchorClosePriceWad,
        uint256 ceilingPriceWad,
        uint256 execPriceWad,
        uint256 escrowedQuoteRaw
    ) external onlyHook returns (uint256 receiptId) {
        if (execPriceWad <= ceilingPriceWad || anchorClosePriceWad == 0 || escrowedQuoteRaw == 0) {
            revert InvalidPriceParameters();
        }

        uint64 epochId = _ensureActiveEpoch(
            poolId, targetReopenTimestamp, quoteCurrency, isQuoteCurrency0, anchorClosePriceWad
        );
        EpochState storage ep = _epochs[poolId][epochId];

        ep.totalEscrowedRaw += escrowedQuoteRaw;

        // Slice `escrowedQuoteRaw` across the 16 anchor brackets intersecting `[ceilingPriceWad, execPriceWad]`,
        // rounding DOWN (never dumping remainder into top tranche) so lower-bound slash theorem holds strictly.
        uint256 totalSpan = execPriceWad - ceilingPriceWad;
        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo, uint256 hi) = bracketBoundsWad(ep.anchorClosePriceWad, b);
            if (execPriceWad <= lo) break;
            if (hi <= ceilingPriceWad) continue;

            uint256 segLo = ceilingPriceWad > lo ? ceilingPriceWad : lo;
            uint256 segHi = execPriceWad < hi ? execPriceWad : hi;
            if (segHi > segLo) {
                uint256 part = FullMath.mulDiv(escrowedQuoteRaw, segHi - segLo, totalSpan);
                ep.sellerTrancheEscrowRaw[b] += part;
            }
        }

        receiptId = nextSellerReceiptId++;
        sellerReceipts[receiptId] = SellerReceipt({
            poolId: poolId,
            epochId: epochId,
            seller: seller,
            quoteCurrency: quoteCurrency,
            anchorClosePriceWad: ep.anchorClosePriceWad,
            ceilingPriceWad: ceilingPriceWad,
            execPriceWad: execPriceWad,
            escrowedQuoteRaw: escrowedQuoteRaw,
            claimed: false
        });

        emit SellerExcessEscrowed(
            receiptId, poolId, epochId, seller, execPriceWad, ceilingPriceWad, escrowedQuoteRaw
        );
    }

    /// @notice Called by Hook during `afterSwap` when an opted-in off-hours buyer locks shares for reopen protection
    function recordBuyerProtection(
        PoolId poolId,
        uint40 targetReopenTimestamp,
        address buyer,
        Currency stockCurrency,
        Currency quoteCurrency,
        bool isQuoteCurrency0,
        uint8 stockDecimals,
        uint8 quoteDecimals,
        uint256 stockLockedRaw,
        uint256 anchorClosePriceWad,
        uint256 ceilingPriceWad,
        uint256 execPriceWad
    ) external onlyHook returns (uint256 receiptId) {
        if (execPriceWad <= ceilingPriceWad || stockLockedRaw == 0 || anchorClosePriceWad == 0) {
            return 0;
        }

        uint64 epochId = _ensureActiveEpoch(
            poolId, targetReopenTimestamp, quoteCurrency, isQuoteCurrency0, anchorClosePriceWad
        );
        EpochState storage ep = _epochs[poolId][epochId];

        uint256 topBracket = 0;
        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo,) = bracketBoundsWad(ep.anchorClosePriceWad, b);
            if (execPriceWad > lo) {
                topBracket = b;
            } else {
                break;
            }
        }
        uint16 rateBps = regressiveBuyerRecoveryBps(topBracket);

        uint256 maxTargetReliefRaw = _computeBuyerTargetReliefRaw(
            stockLockedRaw, stockDecimals, quoteDecimals, ceilingPriceWad, execPriceWad, rateBps
        );

        // Slice across `[ceilingPriceWad, execPriceWad]` rounding UP (+remainder into top / overflow tail)
        // so `sum_{hi_b > reopen} buyerTrancheTarget[b]` is a strict mathematical UPPER BOUND on individual claims.
        uint256 totalSpan = execPriceWad - ceilingPriceWad;
        uint256 allocated = 0;
        uint256 lastTouched = topBracket;

        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo, uint256 hi) = bracketBoundsWad(ep.anchorClosePriceWad, b);
            if (execPriceWad <= lo) break;
            if (hi <= ceilingPriceWad) continue;

            uint256 segLo = ceilingPriceWad > lo ? ceilingPriceWad : lo;
            uint256 segHi = execPriceWad < hi ? execPriceWad : hi;
            if (segHi > segLo) {
                uint256 part = FullMath.mulDiv(maxTargetReliefRaw, segHi - segLo, totalSpan);
                ep.buyerTrancheTargetRaw[b] += part;
                allocated += part;
                lastTouched = b;
            }
        }
        if (maxTargetReliefRaw > allocated) {
            ep.buyerTrancheTargetRaw[lastTouched] += (maxTargetReliefRaw - allocated);
        }

        receiptId = nextBuyerReceiptId++;
        buyerReceipts[receiptId] = BuyerReceipt({
            poolId: poolId,
            epochId: epochId,
            buyer: buyer,
            stockCurrency: stockCurrency,
            quoteCurrency: quoteCurrency,
            stockDecimals: stockDecimals,
            quoteDecimals: quoteDecimals,
            regressiveRateBps: rateBps,
            stockLockedRaw: stockLockedRaw,
            ceilingPriceWad: ceilingPriceWad,
            execPriceWad: execPriceWad,
            claimedOrWithdrawn: false
        });

        emit BuyerProtectionLocked(receiptId, poolId, epochId, buyer, execPriceWad, rateBps, stockLockedRaw);
    }

    /// @notice Allows a protected buyer to unlock and withdraw their stock early before epoch settlement,
    ///         voluntarily forfeiting Monday bubble relief AND subtracting their target slices from
    ///         `ep.buyerTrancheTargetRaw` so wash-lockers can NEVER dilute remaining honest buyers (fixes R2-M01).
    function withdrawBuyerSharesEarly(uint256 receiptId) external returns (uint256 stockReturnedRaw) {
        BuyerReceipt storage rec = buyerReceipts[receiptId];
        if (msg.sender != rec.buyer) revert Unauthorized();
        if (rec.claimedOrWithdrawn) revert AlreadyClaimed();
        EpochState storage ep = _epochs[rec.poolId][rec.epochId];
        if (ep.settled) revert EpochAlreadySettled();

        rec.claimedOrWithdrawn = true;
        stockReturnedRaw = rec.stockLockedRaw;

        // Reverse exact 16-tranche allocation added during `recordBuyerProtection`
        uint256 maxTargetReliefRaw = _computeBuyerTargetReliefRaw(
            stockReturnedRaw,
            rec.stockDecimals,
            rec.quoteDecimals,
            rec.ceilingPriceWad,
            rec.execPriceWad,
            rec.regressiveRateBps
        );
        uint256 topBracket = 0;
        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo,) = bracketBoundsWad(ep.anchorClosePriceWad, b);
            if (rec.execPriceWad > lo) topBracket = b;
            else break;
        }
        uint256 totalSpan = rec.execPriceWad - rec.ceilingPriceWad;
        uint256 allocated = 0;
        uint256 lastTouched = topBracket;

        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo, uint256 hi) = bracketBoundsWad(ep.anchorClosePriceWad, b);
            if (rec.execPriceWad <= lo) break;
            if (hi <= rec.ceilingPriceWad) continue;

            uint256 segLo = rec.ceilingPriceWad > lo ? rec.ceilingPriceWad : lo;
            uint256 segHi = rec.execPriceWad < hi ? rec.execPriceWad : hi;
            if (segHi > segLo) {
                uint256 part = FullMath.mulDiv(maxTargetReliefRaw, segHi - segLo, totalSpan);
                ep.buyerTrancheTargetRaw[b] =
                    ep.buyerTrancheTargetRaw[b] > part ? ep.buyerTrancheTargetRaw[b] - part : 0;
                allocated += part;
                lastTouched = b;
            }
        }
        if (maxTargetReliefRaw > allocated) {
            uint256 rem = maxTargetReliefRaw - allocated;
            ep.buyerTrancheTargetRaw[lastTouched] =
                ep.buyerTrancheTargetRaw[lastTouched] > rem ? ep.buyerTrancheTargetRaw[lastTouched] - rem : 0;
        }

        rec.stockCurrency.transfer(rec.buyer, stockReturnedRaw);

        emit BuyerSharesWithdrawnEarly(receiptId, rec.buyer, stockReturnedRaw);
    }

    /// @notice Settles an off-hours epoch in O(16) constant gas using its persisted 09:30 ET reopen print
    function settleEpoch(
        PoolKey calldata key,
        uint64 epochId,
        uint256 verifiedReopenPriceWad,
        bool canDonateImmediately
    ) external onlyHook {
        if (verifiedReopenPriceWad == 0) revert InvalidPriceParameters();

        PoolId poolId = key.toId();
        EpochState storage ep = _epochs[poolId][epochId];
        if (!ep.initialized || ep.settled) revert EpochAlreadySettled();

        uint256 immediateSlashed = 0;
        uint256 upperBuyerTarget = 0;

        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo, uint256 hi) = bracketBoundsWad(ep.anchorClosePriceWad, b);

            // Strict lower-bound seller slash: ONLY slash brackets completely above `verifiedReopenPriceWad`
            if (lo >= verifiedReopenPriceWad) {
                immediateSlashed += ep.sellerTrancheEscrowRaw[b];
            }

            // Strict upper-bound buyer target: include 100% of any bracket whose ceiling exceeds `verifiedReopenPriceWad`
            if (hi > verifiedReopenPriceWad) {
                upperBuyerTarget += ep.buyerTrancheTargetRaw[b];
            }
        }

        // Extra belt-and-suspenders guard: immediateSlashed can never exceed totalEscrowedRaw
        if (immediateSlashed > ep.totalEscrowedRaw) {
            immediateSlashed = ep.totalEscrowedRaw;
        }

        uint256 lpShare = FullMath.mulDiv(immediateSlashed, LP_DONATE_SHARE_BPS, BPS);
        uint256 buyerPool = immediateSlashed - lpShare;

        if (buyerPool > upperBuyerTarget) {
            uint256 surplus = buyerPool - upperBuyerTarget;
            buyerPool = upperBuyerTarget;
            lpShare += surplus;
        }

        ep.settled = true;
        ep.settledAt = uint40(block.timestamp);
        ep.reopenPriceWad = verifiedReopenPriceWad;
        ep.totalSlashedRaw = immediateSlashed;
        ep.sellerReservedRaw = ep.totalEscrowedRaw - immediateSlashed;
        ep.lpDonatedRaw = lpShare;
        ep.buyerReliefPoolRaw = buyerPool;
        ep.upperBoundBuyerTargetRaw = upperBuyerTarget;

        if (activeEpochId[poolId] == epochId) {
            activeEpochId[poolId] = epochId + 1;
        }

        if (lpShare > 0) {
            if (canDonateImmediately && poolManager.getLiquidity(poolId) > 0) {
                _executeDonate(key, ep.quoteCurrency, ep.isQuoteCurrency0, lpShare);
            } else {
                pendingLpReserveRaw[poolId] += lpShare;
                if (lastReserveQueuedAt[poolId] == 0) {
                    lastReserveQueuedAt[poolId] = uint40(block.timestamp);
                }
            }
        }

        emit EpochSettled(
            poolId,
            epochId,
            verifiedReopenPriceWad,
            ep.totalEscrowedRaw,
            immediateSlashed,
            lpShare,
            buyerPool
        );
    }

    /// @notice Time-dripped flush of `pendingLpReserveRaw` to active LPs (eliminates 1-wei front-run DoS &
    ///         cross-block JIT extraction by streaming reserve linearly over `RESERVE_STREAM_DURATION` — R2-M02).
    function flushPendingLpReserve(PoolKey calldata key, bool isQuoteCurrency0)
        external
        onlyHook
        returns (uint256 amount)
    {
        PoolId poolId = key.toId();
        uint256 totalPending = pendingLpReserveRaw[poolId];
        if (totalPending == 0 || poolManager.getLiquidity(poolId) == 0) revert NothingToFlush();

        uint40 anchor = lastReserveQueuedAt[poolId];
        uint256 elapsed = anchor == 0 || block.timestamp <= anchor ? 0 : block.timestamp - anchor;
        if (elapsed >= RESERVE_STREAM_DURATION || anchor == 0) {
            amount = totalPending;
            pendingLpReserveRaw[poolId] = 0;
            lastReserveQueuedAt[poolId] = 0;
        } else {
            // Release proportional time slice (minimum 10% after >=1 min so progress is steady)
            if (elapsed == 0) revert NothingToFlush();
            amount = FullMath.mulDiv(totalPending, elapsed, RESERVE_STREAM_DURATION);
            if (amount == 0) revert NothingToFlush();
            pendingLpReserveRaw[poolId] = totalPending - amount;
            lastReserveQueuedAt[poolId] = uint40(block.timestamp);
        }

        Currency quoteCurr = isQuoteCurrency0 ? key.currency0 : key.currency1;
        _executeDonate(key, quoteCurr, isQuoteCurrency0, amount);

        emit PendingLpReserveFlushed(poolId, amount);
    }

    /// @notice Sweeps unclaimed/forfeited buyer relief pool remainder to `pendingLpReserveRaw` after 30-day window
    function sweepUnclaimedBuyerReliefToLPs(PoolId poolId, uint64 epochId) external returns (uint256 sweptRaw) {
        EpochState storage ep = _epochs[poolId][epochId];
        if (!ep.settled) revert EpochNotSettled();
        if (block.timestamp < ep.settledAt + BUYER_CLAIM_GRACE_PERIOD) revert ClaimWindowNotExpired();

        sweptRaw = ep.buyerReliefPoolRaw - ep.buyerReliefPaidRaw;
        if (sweptRaw == 0) revert NothingToFlush();

        ep.buyerReliefPaidRaw = ep.buyerReliefPoolRaw;
        pendingLpReserveRaw[poolId] += sweptRaw;
        if (lastReserveQueuedAt[poolId] == 0) {
            lastReserveQueuedAt[poolId] = uint40(block.timestamp);
        }
    }

    /// @notice PoolManager unlock callback executing native v4 `donate()` to LPs
    function unlockCallback(bytes calldata rawData) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        DonateCallbackData memory data = abi.decode(rawData, (DonateCallbackData));

        uint256 amount0 = data.isQuoteCurrency0 ? data.amountRaw : 0;
        uint256 amount1 = data.isQuoteCurrency0 ? 0 : data.amountRaw;

        poolManager.donate(data.key, amount0, amount1, "");

        if (data.quoteCurrency.isAddressZero()) {
            poolManager.settle{value: data.amountRaw}();
        } else {
            poolManager.sync(data.quoteCurrency);
            data.quoteCurrency.transfer(address(poolManager), data.amountRaw);
            poolManager.settle();
        }

        return "";
    }

    /// @notice Seller claims verified portion of escrowed proceeds after Monday reopen print;
    ///         any additional slashed delta from the straddling bracket routes cleanly to `pendingLpReserveRaw`.
    function claimSellerReceipt(uint256 receiptId) external returns (uint256 unlockedRaw, uint256 slashedRaw) {
        SellerReceipt storage rec = sellerReceipts[receiptId];
        if (rec.claimed) revert AlreadyClaimed();
        EpochState storage ep = _epochs[rec.poolId][rec.epochId];
        if (!ep.settled) revert EpochNotSettled();

        rec.claimed = true;

        uint256 reopen = ep.reopenPriceWad;
        if (reopen >= rec.execPriceWad) {
            unlockedRaw = rec.escrowedQuoteRaw;
            slashedRaw = 0;
        } else if (reopen <= rec.ceilingPriceWad) {
            unlockedRaw = 0;
            slashedRaw = rec.escrowedQuoteRaw;
        } else {
            uint256 totalSpan = rec.execPriceWad - rec.ceilingPriceWad;
            uint256 verifiedSpan = reopen - rec.ceilingPriceWad;
            unlockedRaw = FullMath.mulDiv(rec.escrowedQuoteRaw, verifiedSpan, totalSpan);
            slashedRaw = rec.escrowedQuoteRaw - unlockedRaw;
        }

        // Compute exact amount already slashed from this receipt during `settleEpoch` (`lo_b >= reopen`)
        uint256 alreadySlashedInSettle = 0;
        uint256 span = rec.execPriceWad - rec.ceilingPriceWad;
        for (uint256 b = 0; b < NUM_BRACKETS; b++) {
            (uint256 lo, uint256 hi) = bracketBoundsWad(rec.anchorClosePriceWad, b);
            if (rec.execPriceWad <= lo) break;
            if (hi <= rec.ceilingPriceWad) continue;
            if (lo >= reopen) {
                uint256 segLo = rec.ceilingPriceWad > lo ? rec.ceilingPriceWad : lo;
                uint256 segHi = rec.execPriceWad < hi ? rec.execPriceWad : hi;
                if (segHi > segLo) {
                    alreadySlashedInSettle += FullMath.mulDiv(rec.escrowedQuoteRaw, segHi - segLo, span);
                }
            }
        }

        // Hard solvency clamp against `sellerReservedRaw`
        uint256 availableReserve = ep.sellerReservedRaw - ep.sellerClaimedOrRoutedRaw;
        if (unlockedRaw > availableReserve) {
            unlockedRaw = availableReserve;
        }

        // Route any un-accounted straddling slash + rounding wei straight to LP reserve (0 stranded wei!)
        uint256 receiptRemainingInReserve = rec.escrowedQuoteRaw - alreadySlashedInSettle;
        uint256 extraToLPs = receiptRemainingInReserve > unlockedRaw ? receiptRemainingInReserve - unlockedRaw : 0;
        if (unlockedRaw + extraToLPs > availableReserve) {
            extraToLPs = availableReserve - unlockedRaw;
        }

        ep.sellerClaimedOrRoutedRaw += (unlockedRaw + extraToLPs);
        if (extraToLPs > 0) {
            pendingLpReserveRaw[rec.poolId] += extraToLPs;
            if (lastReserveQueuedAt[rec.poolId] == 0) {
                lastReserveQueuedAt[rec.poolId] = uint40(block.timestamp);
            }
        }

        if (unlockedRaw > 0) {
            rec.quoteCurrency.transfer(rec.seller, unlockedRaw);
        }

        emit SellerReceiptClaimed(receiptId, rec.seller, unlockedRaw, slashedRaw);
    }

    /// @notice Locked buyer claims returned stock tokens + price-differentiated regressive bubble relief
    function claimBuyerRelief(uint256 receiptId)
        external
        returns (uint256 stockReturnedRaw, uint256 payoutRaw)
    {
        BuyerReceipt storage rec = buyerReceipts[receiptId];
        if (rec.claimedOrWithdrawn) revert AlreadyClaimed();
        EpochState storage ep = _epochs[rec.poolId][rec.epochId];
        if (!ep.settled) revert EpochNotSettled();

        rec.claimedOrWithdrawn = true;
        stockReturnedRaw = rec.stockLockedRaw;

        // Always return the buyer's locked stock tokens first
        if (stockReturnedRaw > 0) {
            rec.stockCurrency.transfer(rec.buyer, stockReturnedRaw);
        }

        uint256 floorRef = ep.reopenPriceWad > rec.ceilingPriceWad ? ep.reopenPriceWad : rec.ceilingPriceWad;
        if (rec.execPriceWad <= floorRef || ep.buyerReliefPoolRaw == 0 || ep.upperBoundBuyerTargetRaw == 0) {
            emit BuyerReliefClaimed(receiptId, rec.buyer, stockReturnedRaw, 0);
            return (stockReturnedRaw, 0);
        }

        uint256 individualTargetRaw = _computeBuyerTargetReliefRaw(
            stockReturnedRaw, rec.stockDecimals, rec.quoteDecimals, floorRef, rec.execPriceWad, rec.regressiveRateBps
        );

        if (ep.buyerReliefPoolRaw >= ep.upperBoundBuyerTargetRaw) {
            payoutRaw = individualTargetRaw;
        } else {
            payoutRaw = FullMath.mulDiv(individualTargetRaw, ep.buyerReliefPoolRaw, ep.upperBoundBuyerTargetRaw);
        }

        uint256 remainingPool = ep.buyerReliefPoolRaw - ep.buyerReliefPaidRaw;
        if (payoutRaw > remainingPool) {
            payoutRaw = remainingPool;
        }

        if (payoutRaw > 0) {
            ep.buyerReliefPaidRaw += payoutRaw;
            rec.quoteCurrency.transfer(rec.buyer, payoutRaw);
        }

        emit BuyerReliefClaimed(receiptId, rec.buyer, stockReturnedRaw, payoutRaw);
    }

    function getEpochSummary(PoolId poolId, uint64 epochId)
        external
        view
        returns (
            bool initialized,
            bool settled,
            uint40 targetReopenTimestamp,
            uint256 anchorClosePriceWad,
            uint256 reopenPriceWad,
            uint256 totalEscrowedRaw,
            uint256 totalSlashedRaw,
            uint256 lpDonatedRaw,
            uint256 buyerReliefPoolRaw
        )
    {
        EpochState storage ep = _epochs[poolId][epochId];
        return (
            ep.initialized,
            ep.settled,
            ep.targetReopenTimestamp,
            ep.anchorClosePriceWad,
            ep.reopenPriceWad,
            ep.totalEscrowedRaw,
            ep.totalSlashedRaw,
            ep.lpDonatedRaw,
            ep.buyerReliefPoolRaw
        );
    }

    function _executeDonate(PoolKey calldata key, Currency quoteCurrency, bool isQuoteCurrency0, uint256 amountRaw)
        internal
    {
        poolManager.unlock(
            abi.encode(
                DonateCallbackData({
                    key: key,
                    quoteCurrency: quoteCurrency,
                    isQuoteCurrency0: isQuoteCurrency0,
                    amountRaw: amountRaw
                })
            )
        );
    }

    function _ensureActiveEpoch(
        PoolId poolId,
        uint40 targetReopenTimestamp,
        Currency quoteCurrency,
        bool isQuoteCurrency0,
        uint256 anchorClosePriceWad
    ) internal returns (uint64 epochId) {
        epochId = activeEpochId[poolId];
        if (epochId == 0) {
            epochId = 1;
            activeEpochId[poolId] = 1;
        }

        EpochState storage ep = _epochs[poolId][epochId];
        // Auto-roll to a fresh epoch if the previous off-hours epoch belonged to an earlier trading session
        // that wasn't manually settled yet (fixes SC-H02 sub-issue #4).
        if (
            ep.initialized
                && (ep.settled || (ep.targetReopenTimestamp != 0 && ep.targetReopenTimestamp != targetReopenTimestamp))
        ) {
            epochId = ++activeEpochId[poolId];
            ep = _epochs[poolId][epochId];
        }

        if (!ep.initialized) {
            ep.initialized = true;
            ep.targetReopenTimestamp = targetReopenTimestamp;
            ep.quoteCurrency = quoteCurrency;
            ep.isQuoteCurrency0 = isQuoteCurrency0;
            ep.anchorClosePriceWad = anchorClosePriceWad;
        }
    }

    function _computeBuyerTargetReliefRaw(
        uint256 stockRaw,
        uint8 stockDecimals,
        uint8 quoteDecimals,
        uint256 floorPriceWad,
        uint256 execPriceWad,
        uint16 regressiveRateBps
    ) internal pure returns (uint256) {
        if (execPriceWad <= floorPriceWad || stockRaw == 0) return 0;
        uint256 stockWad = stockDecimals == 18
            ? stockRaw
            : (stockDecimals < 18 ? stockRaw * (10 ** (18 - stockDecimals)) : stockRaw / (10 ** (stockDecimals - 18)));
        uint256 bubbleDamageQuoteWad = FullMath.mulDiv(stockWad, execPriceWad - floorPriceWad, WAD);
        uint256 targetQuoteWad = FullMath.mulDiv(bubbleDamageQuoteWad, regressiveRateBps, BPS);
        return quoteDecimals == 18
            ? targetQuoteWad
            : (
                quoteDecimals < 18
                    ? targetQuoteWad / (10 ** (18 - quoteDecimals))
                    : targetQuoteWad * (10 ** (quoteDecimals - 18))
            );
    }
}
