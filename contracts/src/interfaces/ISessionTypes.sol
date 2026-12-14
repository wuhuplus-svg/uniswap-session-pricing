// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";

/// @title ISessionTypes
/// @notice Standardized zero-custody types, reason codes, and ERC-7751-compatible errors for
///         Uniswap v4 Session-Aware Continuous Peer-Correlation Pricing Hooks (#26297 Standard — Audited V3.1).
interface ISessionTypes {
    /// @notice Reference equity market session states
    enum SessionState {
        REGULAR_OPEN,         // 0: NYSE/Nasdaq regular hours (09:30 - 16:00 ET) with fresh print
        EXTENDED_HOURS,       // 1: Pre-market (04:00 - 09:30 ET) or Post-market (16:00 - 20:00 ET)
        CLOSED,               // 2: Overnight / Weekend (65.5h) / NYSE Holiday (up to 89.5h) closure
        REOPEN_AWAITING_FEED, // 3: Clock >= 09:30 ET reopen, waiting for first live oracle print
        REOPEN_DECAY,         // 4: First live reopen print landed; elevated fee decaying smoothly to normal
        ORACLE_STALE,         // 5: Expected open market or uninitialized close, primary feed stale/missing
        CORPORATE_PAUSED      // 6: Issuer/exchange halt (LULD, stock split, merger)
    }

    /// @notice Downstream action classes with distinct failure/risk policies
    enum ActionClass {
        SWAP,                 // 0: Zero-custody AMM spot trade regulated purely by continuous Softplus-Sigmoid LP fee
        BORROW,               // 1: Opening new debt against RWA collateral (peer-predicted fair price - haircut)
        LIQUIDATION           // 2: Liquidating existing credit position (spot-bubble isolated)
    }

    /// @notice Compact wallet-friendly situation codes (mapped by ERC-7751 decoder SDK)
    enum SituationCode {
        NONE,                              // 0
        OFF_HOURS_MAX_FEE_EXCEEDED,        // 1: Opt-in wallet SwapHookData maxAcceptableFeePips exceeded
        REOPEN_AWAITING_FIRST_PRINT,       // 2: Reopen clock passed; waiting for verified NYSE open print
        ORACLE_FEED_STALE,                 // 3: Primary oracle heartbeat expired or uninitialized close
        CORPORATE_ACTION_HALT,             // 4: Asset paused for split/corporate action or emergency halt
        LENDING_EQUITY_LEG_FROZEN          // 5: Liquidation blocked because trigger stems from closed RWA noise
    }

    /// @notice Per-pool continuous curve & risk policy managed by TimelockedPolicyRegistry
    struct SessionPolicy {
        bool enabled;
        bool isStockCurrency0;
        uint8 stockDecimals;
        uint8 quoteDecimals;
        bytes32 sectorId;               // Sector basket ID (bytes32(0) = standalone continuous fallback)
        uint24 minFeePips;              // Asymptotic mean-reversion arb floor (e.g., 100 = 0.01% = 1 bp)
        uint24 normalFeePips;           // Regular hours & equilibrium (z = 0) LP fee (e.g., 500 = 0.05% = 5 bps)
        uint24 maxSurgeFeePips;         // Smooth asymptotic off-hours ceiling (e.g., 500000 = 50.00%)
        uint24 reopenMaxFeePips;        // Initial LP fee right after 09:30 ET reopen print lands (e.g., 20000 = 2.00%)
        uint24 sectorDriftGammaPips;    // Mild sector-wide off-hours drift cushion (e.g., 3500 = 0.35% = 35 bps)
        uint16 lendingHaircutBps;       // Off-hours lending collateral haircut & standalone sigma fallback (e.g., 500 = 5.00%)
        uint32 slopeKMillis;            // Sigmoid steepness k in 1e-3 per sigma (e.g., 1350 = 1.35)
        uint32 driftScaleBps;           // Sector drift tanh scale in bps (e.g., 2000 = 20.00%)
        uint32 reopenDecaySeconds;      // Reopen fee decay window (e.g., 600s = 10 min)
        uint32 maxOracleHeartbeat;      // Max staleness during regular market hours (e.g., 300s)
        uint128 minWitnessLiquidityUsd; // Min TVL (18-dec USD WAD) for external chain TWAP witness (standalone pools)
    }

    /// @notice Calibrated US-exchange 30-day ADV & 2-factor covariance parameters for a sector member
    struct SectorMemberParams {
        PoolId poolId;
        uint64 advWeightWad;            // US Exchange 30-day ADV share u_j in 1e18 WAD (sum_j u_j <= 1e18)
        int64 factor1LoadingWad;        // First ADV-weighted factor loading b_{j,1} in 1e18 WAD (> 0)
        int64 factor2LoadingWad;        // Second residual factor loading b_{j,2} in 1e18 WAD
        uint64 totalVarWad;             // Total off-hours return variance Sigma_{jj} in 1e18 WAD
        uint64 idioVarWad;              // Idiosyncratic residual variance sigma_{id,j}^2 in 1e18 WAD
        uint64 residScaleSigmaWad;      // Residual z-score scale sigma_{scale,j} in 1e18 WAD (>= 0.001e18)
    }

    /// @notice Evaluated market & reference price snapshot returned by SessionOracleAdapter
    struct SessionSnapshot {
        SessionState state;
        uint256 closePriceWad;          // Last regular-session verified print (1e18 quote per 1 stock)
        uint256 effectiveRefPriceWad;   // Reference after one-way high-depth cross-chain witness check
        uint40 primaryUpdatedAt;        // Timestamp of latest primary feed update
        uint40 lastRegularCloseAt;      // Timestamp of the active verified regular-session close anchor
        uint40 sessionOpenTimestamp;    // Current/most-recent regular session open timestamp
        uint40 nextReopenTimestamp;     // Next unprinted regular session open timestamp (e.g., Mon 09:30 ET)
        uint40 reopenAnchorTimestamp;   // Verified timestamp when today's first reopen print landed
        bool usedCrossChainWitness;     // True if verified external witness raised effectiveRefPriceWad
    }

    /// @notice Optional wallet-decodable hookData payload (64 bytes ABI) for opt-in fee guardrails.
    ///         Empty hookData ("") never reverts on dynamic-fee surges (100% aggregator-compatible).
    struct SwapHookData {
        bool enforceMaxFeeGuard;        // True if wallet wants an ERC-7751 revert when active fee > maxAcceptableFeePips
        uint24 maxAcceptableFeePips;    // Wallet-specified maximum acceptable dynamic LP fee in pips (1e-6)
    }

    /// @notice Standard ERC-7751-inner typed error for wallets & aggregators
    error SessionPolicyBlocked(
        uint8 situationCode,
        bool isEmergencyOverride,
        uint128 currentPriceWad,
        uint128 boundPriceWad,
        uint40 resumeTimestamp
    );
}
