// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ISessionTypes
/// @notice Standardized types, reason codes, and ERC-7751-compatible errors for
///         Uniswap v4 Session-Aware Pricing Hooks (#26297 Standard — Audited V2.1).
interface ISessionTypes {
    /// @notice Reference equity market session states
    enum SessionState {
        REGULAR_OPEN,        // 0: NYSE/Nasdaq regular hours (09:30 - 16:00 ET) with fresh print
        EXTENDED_HOURS,      // 1: Pre-market (04:00 - 09:30 ET) or Post-market (16:00 - 20:00 ET)
        CLOSED,              // 2: Overnight / Weekend (65.5h) / NYSE Holiday (up to 89.5h) closure
        REOPEN_AWAITING_FEED,// 3: Clock >= 09:30 ET reopen, waiting for first live oracle print
        REOPEN_DECAY,        // 4: First live reopen print landed; elevated fee decaying to normal
        ORACLE_STALE,        // 5: Expected open market, but primary feed exceeded heartbeat
        CORPORATE_PAUSED     // 6: Issuer/exchange halt (LULD, stock split, merger)
    }

    /// @notice Downstream action classes with distinct failure/risk policies
    enum ActionClass {
        SWAP,                // 0: AMM spot trade (continuous discovery + soft guardrail + seller escrow)
        BORROW,              // 1: Opening new debt against RWA collateral (conservative haircut)
        LIQUIDATION          // 2: Liquidating existing credit position (spot-bubble isolated)
    }

    /// @notice Compact wallet-friendly situation codes (mapped by ERC-7751 decoder SDK)
    enum SituationCode {
        NONE,                                    // 0
        OFF_HOURS_SOFT_GUARD_CONFIRM,            // 1: Price > safeCeiling while closed; wallet must confirm premium
        REOPEN_AWAITING_FIRST_PRINT,             // 2: Reopen clock passed; waiting for verified NYSE open print
        ORACLE_FEED_STALE,                       // 3: Primary oracle heartbeat expired during active session
        CORPORATE_ACTION_HALT,                   // 4: Asset paused for split/corporate action or emergency halt
        EXACT_OUTPUT_IN_ESCROW_ZONE,             // 5: Must use exactInput when trading in off-hours escrow/lock band
        LENDING_EQUITY_LEG_FROZEN,               // 6: Liquidation blocked because trigger stems from closed RWA noise
        OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED,   // 7: Must pass explicit EOA beneficiary in hookData for escrow/relief
        CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED, // 8: Single sell spanning above->below safeCeiling must split at bound
        SAME_BLOCK_JIT_LIQUIDITY_BLOCKED         // 9: Same-block add+remove JIT liquidity blocked to protect LP donations
    }

    /// @notice Per-pool risk & fee policy managed by TimelockedPolicyRegistry
    struct SessionPolicy {
        bool enabled;
        bool isStockCurrency0;
        uint8 stockDecimals;
        uint8 quoteDecimals;
        uint16 safeBandBps;             // Zero-escrow closed band above ref (e.g., 500 = +5.00%)
        uint16 extendedBandBps;         // Pre/post-market zero-escrow band (e.g., 300 = +3.00%)
        uint16 sellerEscrowRatioBps;    // % of excess above safeCeiling locked until reopen (e.g., 8000 = 80%)
        uint24 normalFeePips;           // Regular hours LP fee in pips (1e-6, e.g., 3000 = 0.30%)
        uint24 maxSurgeFeePips;         // Max off-hours elastic surge LP fee (e.g., 300000 = 30.00%)
        uint24 reopenMaxFeePips;        // Initial LP fee right after reopen print lands (e.g., 25000 = 2.50%)
        uint32 reopenDecaySeconds;      // Reopen fee decay window (e.g., 600s = 10 min)
        uint32 maxOracleHeartbeat;      // Max staleness during regular market hours (e.g., 300s)
        uint128 minWitnessLiquidityUsd; // Min TVL (18-dec USD WAD) for external chain TWAP witness
        uint128 initialStockReserve;    // Baseline virtual stock inventory (raw stock units) for depletion fee
    }

    /// @notice Evaluated market & reference price snapshot returned by SessionOracleAdapter
    struct SessionSnapshot {
        SessionState state;
        uint256 closePriceWad;          // Last regular-session verified print (1e18 quote per 1 stock)
        uint256 effectiveRefPriceWad;   // Reference after one-way high-depth cross-chain witness check
        uint40 primaryUpdatedAt;        // Timestamp of latest primary feed update
        uint40 sessionOpenTimestamp;    // Current/most-recent regular session open timestamp
        uint40 nextReopenTimestamp;     // Next regular session open timestamp (e.g., Mon 09:30 ET)
        uint40 reopenAnchorTimestamp;   // Verified timestamp when today's first reopen print landed
        bool usedCrossChainWitness;     // True if verified external witness raised effectiveRefPriceWad
    }

    /// @notice Wallet-decodable hookData payload (96 bytes ABI) passed by routers/frontends
    struct SwapHookData {
        address beneficiary;            // Actual end-user wallet (prevents router/MEV refund hijacking)
        bool confirmOffHoursPremium;    // Explicit user opt-in when buying beyond safeBandBps
        bool lockForBuyerProtection;    // Locks purchased shares until reopen to qualify for bubble relief
    }

    /// @notice Standard ERC-7751-inner typed error for wallets & aggregators
    /// @param situationCode Typed situation enum (uint8)
    /// @param isEmergencyOverride True if triggered by guardian ratchet rather than pre-published rule
    /// @param currentPriceWad Current pool spot price (saturated uint128, 1e18 WAD)
    /// @param boundPriceWad Active safe threshold price (saturated uint128, 1e18 WAD)
    /// @param resumeTimestamp Next NYSE regular reopen Unix timestamp (0 if pending announcement)
    error SessionPolicyBlocked(
        uint8 situationCode,
        bool isEmergencyOverride,
        uint128 currentPriceWad,
        uint128 boundPriceWad,
        uint40 resumeTimestamp
    );
}
