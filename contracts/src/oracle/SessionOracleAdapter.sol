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
/// @notice Audited V2.1 RWA Session Clock, Persistent Reopen Print Registry & One-Way High-Depth Witness.
/// @dev Remediates SC-H02 (persists exact 09:30 ET reopen print per session day),
///      SC-H04 (AggregatorV3 close tracking, strict round staleness, and unified `reopenAnchorTimestamp`),
///      SC-M01 (year-keyed holiday bitmaps + unconfigured holiday fail-safe), and SC-L01 (Ownable2Step + setFeeder).
contract SessionOracleAdapter is ISessionTypes {
    uint256 public constant MAX_WITNESS_STALENESS = 15 minutes;
    // If no print arrives within 45 min after calendar 09:30 ET, treat day as unconfigured holiday/closure
    // rather than bricking 24/7 DEX swaps all day in `REOPEN_AWAITING_FEED` (SC-M01 defense-in-depth).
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
        uint40 firstReopenPrintAt;       // Timestamp when first print >= current day 09:30 ET arrived
        uint40 lastTrackedOpenUtc;       // Tracks which trading day `firstReopenPrintAt` belongs to
        StreamStatusOverride statusOverride;
    }

    struct CrossChainWitness {
        uint256 twapPriceWad;            // Time-weighted average price on external reference venue (1e18 WAD)
        uint256 venueLiquidityUsdWad;    // Verified TVL depth of external venue in 18-dec USD
        uint40 updatedAt;
    }

    address public owner;
    address public pendingOwner;
    address public feeder;
    address public authorizedHook;

    mapping(uint256 => NYSECalendar.YearBitmaps) public yearlyBitmaps;
    mapping(PoolId => AssetFeedConfig) public assetFeeds;
    mapping(PoolId => CrossChainWitness) public crossChainWitnesses;
    // Immutable persisted 09:30 ET reopen print for each `(poolId, sessionOpenUtc)` (fixes SC-H02 intraday timing game)
    mapping(PoolId => mapping(uint40 => uint256)) public reopenPrintByOpenUtc;

    error Unauthorized();
    error InvalidAddress();
    error InvalidPrice();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event FeederUpdated(address indexed oldFeeder, address indexed newFeeder);
    event PrimaryPrintPushed(
        PoolId indexed poolId, uint256 priceWad, uint40 updatedAt, bool isRegularPrint, StreamStatusOverride status
    );
    event ReopenPrintLatched(PoolId indexed poolId, uint40 indexed sessionOpenUtc, uint256 reopenPriceWad);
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

    modifier onlyHook() {
        if (msg.sender != authorizedHook) revert Unauthorized();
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

    function setAuthorizedHook(address _hook) external onlyOwner {
        if (_hook == address(0)) revert InvalidAddress();
        authorizedHook = _hook;
    }

    /// @notice Configures NYSE holiday & early-close bitmaps for a specific calendar `year` (e.g. 2026, 2027)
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
    }

    /// @notice Updates primary equity print (via pull-stream verifier or authorized keeper)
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

        (, uint40 currentOpenUtc,) = _classifyNow();

        if (isRegularSessionPrint) {
            cfg.lastRegularCloseWad = priceWad;
            if (block.timestamp >= currentOpenUtc && cfg.lastTrackedOpenUtc != currentOpenUtc) {
                cfg.lastTrackedOpenUtc = currentOpenUtc;
                cfg.firstReopenPrintAt = uint40(block.timestamp);
            }
            if (block.timestamp >= currentOpenUtc && reopenPrintByOpenUtc[poolId][currentOpenUtc] == 0) {
                reopenPrintByOpenUtc[poolId][currentOpenUtc] = priceWad;
                emit ReopenPrintLatched(poolId, currentOpenUtc, priceWad);
            }
        }

        emit PrimaryPrintPushed(poolId, priceWad, uint40(block.timestamp), isRegularSessionPrint, statusOverride);
    }

    /// @notice Syncs push-based `AggregatorV3` live prints into persistent close & reopen checkpoints (fixes SC-H04)
    function syncAggregatorCheckpoint(PoolId poolId) external {
        AssetFeedConfig storage cfg = assetFeeds[poolId];
        if (cfg.primaryAggregator == address(0)) return;

        (uint256 livePriceWad, uint40 updatedAt) = _readPrimaryPrice(cfg);
        if (livePriceWad == 0 || updatedAt == 0) return;

        (NYSECalendar.CalendarWindow calWin, uint40 todayOpenUtc,) = _classifyNow();
        if (calWin == NYSECalendar.CalendarWindow.REGULAR && updatedAt >= todayOpenUtc) {
            cfg.lastRegularCloseWad = livePriceWad;
            if (cfg.lastTrackedOpenUtc != todayOpenUtc) {
                cfg.lastTrackedOpenUtc = todayOpenUtc;
                cfg.firstReopenPrintAt = updatedAt;
            }
            if (reopenPrintByOpenUtc[poolId][todayOpenUtc] == 0) {
                reopenPrintByOpenUtc[poolId][todayOpenUtc] = livePriceWad;
                emit ReopenPrintLatched(poolId, todayOpenUtc, livePriceWad);
            }
        }
    }

    /// @notice Updates auxiliary external-chain TWAP witness (e.g., high-TVL Ethereum/Arbitrum/24x7 venue)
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

    /// @notice Returns verified persisted reopen print for `targetReopenUtc`, latching current regular print if on that day
    function getOrLatchVerifiedReopenPrint(PoolId poolId, SessionPolicy memory policy, uint40 targetReopenUtc)
        external
        onlyHook
        returns (uint256 reopenPriceWad)
    {
        reopenPriceWad = reopenPrintByOpenUtc[poolId][targetReopenUtc];
        if (reopenPriceWad > 0) return reopenPriceWad;

        SessionSnapshot memory snap = evaluateSession(poolId, policy, 0);
        if (
            (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY)
                && snap.sessionOpenTimestamp == targetReopenUtc && snap.primaryUpdatedAt >= targetReopenUtc
        ) {
            reopenPriceWad = snap.closePriceWad;
            reopenPrintByOpenUtc[poolId][targetReopenUtc] = reopenPriceWad;
            emit ReopenPrintLatched(poolId, targetReopenUtc, reopenPriceWad);
        }
    }

    /// @notice Evaluates session state & one-way cross-chain adjusted reference price
    function evaluateSession(PoolId poolId, SessionPolicy memory policy, uint256 localSpotPriceWad)
        public
        view
        returns (SessionSnapshot memory snap)
    {
        AssetFeedConfig memory cfg = assetFeeds[poolId];
        (uint256 livePriceWad, uint40 updatedAt) = _readPrimaryPrice(cfg);
        (NYSECalendar.CalendarWindow calWin, uint40 todayOpenUtc, uint40 nextOpenUtc, bool curYearConfigured) =
            _classifyNowWithConfig();

        snap.primaryUpdatedAt = updatedAt;
        snap.sessionOpenTimestamp = todayOpenUtc;
        snap.nextReopenTimestamp = nextOpenUtc;

        // Reflect AggregatorV3 updates only when `updatedAt` fell inside today's regular window [09:30, 16:00 ET]
        uint256 latestKnownClose = cfg.lastRegularCloseWad > 0 ? cfg.lastRegularCloseWad : livePriceWad;
        if (
            cfg.primaryAggregator != address(0) && livePriceWad > 0 && updatedAt >= todayOpenUtc
                && updatedAt <= uint256(todayOpenUtc) + 23_400
        ) {
            latestKnownClose = livePriceWad;
        }
        snap.closePriceWad = latestKnownClose;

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
            if (livePriceWad == 0 || updatedAt == 0) {
                snap.state = SessionState.ORACLE_STALE;
            } else if (cfg.statusOverride == StreamStatusOverride.USE_CALENDAR && updatedAt < todayOpenUtc) {
                // If yearly holiday bitmap IS configured, today is a known open trading day -> >45m delay is ORACLE_STALE!
                // Fallback to CLOSED only when yearly holiday bitmap was left unconfigured (fixes R2-H02).
                if (block.timestamp > uint256(todayOpenUtc) + MAX_REOPEN_AWAIT_WINDOW) {
                    snap.state = curYearConfigured ? SessionState.ORACLE_STALE : SessionState.CLOSED;
                } else {
                    snap.state = SessionState.REOPEN_AWAITING_FEED;
                }
            } else if (policy.maxOracleHeartbeat > 0 && block.timestamp > updatedAt + policy.maxOracleHeartbeat) {
                snap.state = SessionState.ORACLE_STALE;
            } else {
                snap.closePriceWad = livePriceWad;
                uint40 anchorReopen = cfg.lastTrackedOpenUtc == todayOpenUtc ? cfg.firstReopenPrintAt : todayOpenUtc;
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

        // 2. One-Way High-Depth Cross-Chain Auxiliary Witness Adjustment
        snap.effectiveRefPriceWad = snap.closePriceWad;
        if (
            (snap.state == SessionState.CLOSED || snap.state == SessionState.EXTENDED_HOURS)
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

    function _classifyNow()
        internal
        view
        returns (NYSECalendar.CalendarWindow win, uint40 todayOpenUtc, uint40 nextOpenUtc)
    {
        (win, todayOpenUtc, nextOpenUtc,) = _classifyNowWithConfig();
    }

    function _classifyNowWithConfig()
        internal
        view
        returns (NYSECalendar.CalendarWindow win, uint40 todayOpenUtc, uint40 nextOpenUtc, bool curYearConfigured)
    {
        uint256 offset = NYSECalendar.easternOffsetSeconds(block.timestamp);
        (uint256 etYear,,) = NYSECalendar.daysToDate((block.timestamp - offset) / 86_400);
        NYSECalendar.YearBitmaps memory curBm = yearlyBitmaps[etYear];
        curYearConfigured = curBm.configured;
        (win, todayOpenUtc, nextOpenUtc) =
            NYSECalendar.classifyTimestamp(block.timestamp, curBm, yearlyBitmaps[etYear + 1]);
    }

    function _readPrimaryPrice(AssetFeedConfig memory cfg)
        internal
        view
        returns (uint256 priceWad, uint40 updatedAt)
    {
        if (cfg.primaryAggregator != address(0)) {
            IAggregatorV3 agg = IAggregatorV3(cfg.primaryAggregator);
            (uint80 roundId, int256 answer,, uint256 aggUpdatedAt, uint80 answeredInRound) = agg.latestRoundData();
            if (answer <= 0 || aggUpdatedAt == 0 || answeredInRound < roundId) {
                return (0, 0);
            }
            uint8 dec = agg.decimals();
            uint256 raw = uint256(answer);
            priceWad = dec == 18 ? raw : (dec < 18 ? raw * (10 ** (18 - dec)) : raw / (10 ** (dec - 18)));
            updatedAt = uint40(aggUpdatedAt);
            return (priceWad, updatedAt);
        }
        return (cfg.manualPrimaryPriceWad, cfg.primaryUpdatedAt);
    }
}
