// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {ISessionTypes} from "../interfaces/ISessionTypes.sol";
import {NYSECalendar} from "../libraries/NYSECalendar.sol";

/// @notice Minimal Chainlink AggregatorV3 push-feed interface
interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title SessionOracleAdapter
/// @notice Audited V3.1 Zero-Custody RWA Session Clock, Verified Close Tracker & One-Way High-Depth Witness.
/// @dev Security remediations:
///      - CRITICAL-01 / H-01: Preserves `nextReopenTimestamp = todayOpenUtc` during `REOPEN_AWAITING_FEED`
///        and tracks `lastRegularCloseAt` across midnight/weekend rollovers.
///      - H-04: Classifies `AggregatorV3.updatedAt` directly via `NYSECalendar.classifyTimestamp` (handling
///        `13:00 ET` early-close half-days and preventing `00:00:00 ET` midnight close-price snap-backs).
///      - M-02: Fails closed to `ORACLE_STALE` whenever `closePriceWad == 0` (even during off-hours).
///      - L-04: Wraps `IAggregatorV3` calls in `try/catch` so upstream reverts map cleanly to `ORACLE_STALE`.
///      - LOW-03 / I-01 / I-02: Removed dead V2 escrow methods/storage and skipped witness SLOAD on sector pools.
contract SessionOracleAdapter is ISessionTypes {
    uint256 public constant MAX_WITNESS_STALENESS = 15 minutes;
    uint256 public constant MAX_REOPEN_AWAIT_WINDOW = 45 minutes;

    enum StreamStatusOverride {
        USE_CALENDAR,     // 0: Derive session state from NYSECalendar + primary feed heartbeat
        STREAM_REGULAR,   // 1: Explicit Data Stream regular open
        STREAM_EXTENDED,  // 2: Explicit Data Stream pre/post/overnight
        STREAM_CLOSED,    // 3: Explicit Data Stream market closed
        CORPORATE_PAUSE   // 4: Explicit issuer corporate-action pause (stock split, LULD halt)
    }

    struct AssetFeedConfig {
        address primaryAggregator;       // Optional AggregatorV3 push feed
        uint256 manualPrimaryPriceWad;   // Direct stream/keeper pushed regular/live price (1e18 WAD)
        uint256 lastRegularCloseWad;     // Last verified regular-session print (1e18 WAD)
        uint40 primaryUpdatedAt;
        uint40 lastRegularCloseAt;       // Exact timestamp of `lastRegularCloseWad`
        uint40 firstReopenPrintAt;       // Timestamp when first print >= current day 09:30 ET arrived
        uint40 lastTrackedOpenUtc;       // Tracks which trading day `firstReopenPrintAt` belongs to
        StreamStatusOverride statusOverride;
    }

    struct CrossChainWitness {
        uint256 twapPriceWad;
        uint256 venueLiquidityUsdWad;
        uint40 updatedAt;
    }

    address public owner;
    address public pendingOwner;
    address public feeder;

    mapping(uint256 => NYSECalendar.YearBitmaps) public yearlyBitmaps;
    mapping(PoolId => AssetFeedConfig) public assetFeeds;
    mapping(PoolId => CrossChainWitness) public crossChainWitnesses;

    error Unauthorized();
    error InvalidAddress();
    error InvalidPrice();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event FeederUpdated(address indexed oldFeeder, address indexed newFeeder);
    event PrimaryPrintPushed(
        PoolId indexed poolId, uint256 priceWad, uint40 updatedAt, bool isRegularPrint, StreamStatusOverride status
    );
    event CrossChainWitnessUpdated(
        PoolId indexed poolId, uint256 twapPriceWad, uint256 venueLiquidityUsdWad, uint40 updatedAt
    );
    event YearlyBitmapsUpdated(
        uint256 indexed year, uint256 holidayLow, uint256 holidayHigh, uint256 earlyLow, uint256 earlyHigh
    );

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyAuthorized() {
        if (msg.sender != owner && msg.sender != feeder) revert Unauthorized();
        _;
    }

    constructor(address _owner, address _feeder) {
        if (_owner == address(0) || _feeder == address(0)) revert InvalidAddress();
        owner = _owner;
        feeder = _feeder;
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

    function setFeeder(address newFeeder) external onlyOwner {
        if (newFeeder == address(0)) revert InvalidAddress();
        emit FeederUpdated(feeder, newFeeder);
        feeder = newFeeder;
    }

    function setYearlyCalendarBitmaps(
        uint256 year,
        uint256 _holidayLow,
        uint256 _holidayHigh,
        uint256 _earlyCloseLow,
        uint256 _earlyCloseHigh
    ) external onlyAuthorized {
        yearlyBitmaps[year] = NYSECalendar.YearBitmaps({
            configured: true,
            holidayLow: _holidayLow,
            holidayHigh: _holidayHigh,
            earlyCloseLow: _earlyCloseLow,
            earlyCloseHigh: _earlyCloseHigh
        });
        emit YearlyBitmapsUpdated(year, _holidayLow, _holidayHigh, _earlyCloseLow, _earlyCloseHigh);
    }

    function setAggregator(PoolId poolId, address aggregator, uint256 initialCloseWad) external onlyAuthorized {
        if (initialCloseWad == 0) revert InvalidPrice();
        AssetFeedConfig storage cfg = assetFeeds[poolId];
        cfg.primaryAggregator = aggregator;
        cfg.lastRegularCloseWad = initialCloseWad;
        cfg.manualPrimaryPriceWad = initialCloseWad;
        cfg.primaryUpdatedAt = uint40(block.timestamp);
        cfg.lastRegularCloseAt = uint40(block.timestamp);
    }

    function pushPrimaryPrint(
        PoolId poolId,
        uint256 priceWad,
        bool isRegularSessionPrint,
        StreamStatusOverride statusOverride
    ) external onlyAuthorized {
        if (priceWad == 0) revert InvalidPrice();
        AssetFeedConfig storage cfg = assetFeeds[poolId];
        cfg.manualPrimaryPriceWad = priceWad;
        cfg.primaryUpdatedAt = uint40(block.timestamp);
        cfg.statusOverride = statusOverride;

        (, uint40 currentOpenUtc,,) = _classifyTimestamp(block.timestamp);

        if (isRegularSessionPrint) {
            cfg.lastRegularCloseWad = priceWad;
            cfg.lastRegularCloseAt = uint40(block.timestamp);
            if (block.timestamp >= currentOpenUtc && cfg.lastTrackedOpenUtc != currentOpenUtc) {
                cfg.lastTrackedOpenUtc = currentOpenUtc;
                cfg.firstReopenPrintAt = uint40(block.timestamp);
            }
        }

        emit PrimaryPrintPushed(poolId, priceWad, uint40(block.timestamp), isRegularSessionPrint, statusOverride);
    }

    /// @notice Syncs push-based `AggregatorV3` regular-hours prints regardless of when sync is called (fixes H-04)
    function syncAggregatorCheckpoint(PoolId poolId) external {
        AssetFeedConfig storage cfg = assetFeeds[poolId];
        if (cfg.primaryAggregator == address(0)) return;

        (uint256 livePriceWad, uint40 updatedAt) = _readPrimaryPrice(cfg);
        if (livePriceWad == 0 || updatedAt == 0) return;

        (NYSECalendar.CalendarWindow printWin, uint40 printDayOpenUtc,,) = _classifyTimestamp(updatedAt);
        if (printWin == NYSECalendar.CalendarWindow.REGULAR && updatedAt >= cfg.lastRegularCloseAt) {
            cfg.lastRegularCloseWad = livePriceWad;
            cfg.lastRegularCloseAt = updatedAt;
            if (cfg.lastTrackedOpenUtc != printDayOpenUtc) {
                cfg.lastTrackedOpenUtc = printDayOpenUtc;
                cfg.firstReopenPrintAt = updatedAt;
            }
        }
    }

    function pushCrossChainWitness(PoolId poolId, uint256 twapPriceWad, uint256 venueLiquidityUsdWad)
        external
        onlyAuthorized
    {
        if (twapPriceWad == 0) revert InvalidPrice();
        crossChainWitnesses[poolId] = CrossChainWitness({
            twapPriceWad: twapPriceWad,
            venueLiquidityUsdWad: venueLiquidityUsdWad,
            updatedAt: uint40(block.timestamp)
        });
        emit CrossChainWitnessUpdated(poolId, twapPriceWad, venueLiquidityUsdWad, uint40(block.timestamp));
    }

    /// @notice Evaluates session state, persistent regular close anchor, and standalone cross-chain witness
    function evaluateSession(PoolId poolId, SessionPolicy memory policy, uint256 localSpotPriceWad)
        public
        view
        returns (SessionSnapshot memory snap)
    {
        AssetFeedConfig memory cfg = assetFeeds[poolId];
        (uint256 livePriceWad, uint40 updatedAt) = _readPrimaryPrice(cfg);
        (NYSECalendar.CalendarWindow calWin, uint40 todayOpenUtc, uint40 nextOpenUtc, bool curYearConfigured) =
            _classifyTimestamp(block.timestamp);

        snap.primaryUpdatedAt = updatedAt;
        snap.sessionOpenTimestamp = todayOpenUtc;
        snap.nextReopenTimestamp = nextOpenUtc;

        // Classify `updatedAt` directly so Friday closing prints remain valid across 16:00 ET & 00:00 ET midnight
        // and 13:00 ET early-close half-days are respected (fixes H-04)
        uint256 latestKnownClose = cfg.lastRegularCloseWad;
        uint40 latestCloseAt = cfg.lastRegularCloseAt;
        if (cfg.primaryAggregator != address(0) && livePriceWad > 0 && updatedAt > 0 && updatedAt >= latestCloseAt) {
            (NYSECalendar.CalendarWindow printWin,,,) = _classifyTimestamp(updatedAt);
            if (printWin == NYSECalendar.CalendarWindow.REGULAR) {
                latestKnownClose = livePriceWad;
                latestCloseAt = updatedAt;
            }
        }
        snap.closePriceWad = latestKnownClose;
        snap.lastRegularCloseAt = latestCloseAt;

        // 1. Determine SessionState
        if (cfg.statusOverride == StreamStatusOverride.CORPORATE_PAUSE) {
            snap.state = SessionState.CORPORATE_PAUSED;
        } else if (cfg.statusOverride == StreamStatusOverride.STREAM_CLOSED) {
            snap.state = SessionState.CLOSED;
        } else if (cfg.statusOverride == StreamStatusOverride.STREAM_EXTENDED) {
            snap.state = SessionState.EXTENDED_HOURS;
        } else if (
            cfg.statusOverride == StreamStatusOverride.STREAM_REGULAR || calWin == NYSECalendar.CalendarWindow.REGULAR
        ) {
            // For manual/stream feeds, require a verified regular-session print (`isRegularSessionPrint == true`) to unlock 09:30 ET reopen (fixes R2-L-02)
            uint256 regPriceWad = cfg.primaryAggregator == address(0) ? cfg.lastRegularCloseWad : livePriceWad;
            uint40 regUpdatedAt = cfg.primaryAggregator == address(0) ? cfg.lastRegularCloseAt : updatedAt;

            if (regPriceWad == 0 || regUpdatedAt == 0) {
                snap.state = SessionState.ORACLE_STALE;
            } else if (cfg.statusOverride == StreamStatusOverride.USE_CALENDAR && regUpdatedAt < todayOpenUtc) {
                // Today's reopen print has NOT landed yet -> keep nextReopenTimestamp pinned to todayOpenUtc (CRITICAL-01 / H-01)
                snap.nextReopenTimestamp = todayOpenUtc;
                if (block.timestamp > uint256(todayOpenUtc) + MAX_REOPEN_AWAIT_WINDOW) {
                    snap.state = curYearConfigured ? SessionState.ORACLE_STALE : SessionState.CLOSED;
                } else {
                    snap.state = SessionState.REOPEN_AWAITING_FEED;
                }
            } else if (policy.maxOracleHeartbeat > 0 && block.timestamp > regUpdatedAt + policy.maxOracleHeartbeat) {
                snap.state = SessionState.ORACLE_STALE;
            } else {
                snap.closePriceWad = regPriceWad;
                snap.lastRegularCloseAt = regUpdatedAt;
                uint40 anchorReopen = cfg.lastTrackedOpenUtc == todayOpenUtc ? cfg.firstReopenPrintAt : regUpdatedAt;
                if (anchorReopen < todayOpenUtc) anchorReopen = todayOpenUtc;
                snap.reopenAnchorTimestamp = anchorReopen;

                if (policy.reopenDecaySeconds > 0 && block.timestamp < anchorReopen + policy.reopenDecaySeconds) {
                    snap.state = SessionState.REOPEN_DECAY;
                } else {
                    snap.state = SessionState.REGULAR_OPEN;
                }
            }
        } else if (calWin == NYSECalendar.CalendarWindow.EXTENDED) {
            snap.state = SessionState.EXTENDED_HOURS;
        } else {
            snap.state = SessionState.CLOSED;
        }

        // Fail closed to ORACLE_STALE if closePriceWad was never initialized (fixes M-02)
        if (snap.closePriceWad == 0 && snap.state != SessionState.CORPORATE_PAUSED) {
            snap.state = SessionState.ORACLE_STALE;
        }

        // 2. One-Way High-Depth Cross-Chain Witness (evaluated ONLY on standalone pools where sectorId == bytes32(0) — fixes I-02)
        snap.effectiveRefPriceWad = snap.closePriceWad;
        if (
            policy.sectorId == bytes32(0)
                && (snap.state == SessionState.CLOSED || snap.state == SessionState.EXTENDED_HOURS)
                && localSpotPriceWad > snap.closePriceWad && policy.minWitnessLiquidityUsd > 0
        ) {
            CrossChainWitness memory wit = crossChainWitnesses[poolId];
            if (
                wit.updatedAt > 0 && block.timestamp <= wit.updatedAt + MAX_WITNESS_STALENESS
                    && wit.venueLiquidityUsdWad >= policy.minWitnessLiquidityUsd
                    && wit.twapPriceWad > snap.closePriceWad
            ) {
                snap.effectiveRefPriceWad =
                    localSpotPriceWad < wit.twapPriceWad ? localSpotPriceWad : wit.twapPriceWad;
                snap.usedCrossChainWitness = true;
            }
        }
    }

    function _classifyTimestamp(uint256 ts)
        internal
        view
        returns (NYSECalendar.CalendarWindow win, uint40 dayOpenUtc, uint40 nextOpenUtc, bool yearConfigured)
    {
        uint256 offset = NYSECalendar.easternOffsetSeconds(ts);
        (uint256 etYear,,) = NYSECalendar.daysToDate((ts - offset) / 86_400);
        NYSECalendar.YearBitmaps memory curBm = yearlyBitmaps[etYear];
        yearConfigured = curBm.configured;
        (win, dayOpenUtc, nextOpenUtc) = NYSECalendar.classifyTimestamp(ts, curBm, yearlyBitmaps[etYear + 1]);
    }

    /// @dev Trapped external AggregatorV3 reader (never bricks on upstream reverts — fixes L-04)
    function _readPrimaryPrice(AssetFeedConfig memory cfg)
        internal
        view
        returns (uint256 priceWad, uint40 updatedAt)
    {
        if (cfg.primaryAggregator != address(0)) {
            IAggregatorV3 agg = IAggregatorV3(cfg.primaryAggregator);
            uint8 dec;
            try agg.decimals() returns (uint8 d) {
                dec = d;
            } catch {
                return (0, 0);
            }
            if (dec > 36) return (0, 0);

            try agg.latestRoundData() returns (
                uint80 roundId, int256 answer, uint256, uint256 aggUpdatedAt, uint80 answeredInRound
            ) {
                if (answer <= 0 || aggUpdatedAt == 0 || aggUpdatedAt > block.timestamp || answeredInRound < roundId) {
                    return (0, 0);
                }
                uint256 raw = uint256(answer);
                priceWad = dec == 18 ? raw : (dec < 18 ? raw * (10 ** (18 - dec)) : raw / (10 ** (dec - 18)));
                updatedAt = uint40(aggUpdatedAt);
                return (priceWad, updatedAt);
            } catch {
                return (0, 0);
            }
        }
        return (cfg.manualPrimaryPriceWad, cfg.primaryUpdatedAt);
    }
}
