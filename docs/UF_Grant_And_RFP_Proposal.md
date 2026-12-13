# Uniswap Foundation Open Grant, Security Fund (UFSF) & DAO RFP Proposal (V2.1 Audited)

## 1. Project Overview

- **Project Title**: Open Session-Aware Pricing & Contingent Escrow Standard for Uniswap v4 RWA Pools
- **Applicant / Lead Maintainer**: `wuhuplus-svg`
- **Open-Source Reference Repository (MIT)**: https://github.com/wuhuplus-svg/uniswap-session-pricing
- **Live Robinhood Chain Testnet (`46630`) Deployment**:
  - `SessionAwarePricingHook`: `0xd7C3acB24fAf5da6113A108e12820E166B055Ac4` (connected to canonical Uniswap v4 `PoolManager` `0x8366a39CC670B4001A1121B8F6A443A643e40951`)
  - `EscrowSettlementVault`: `0x4dAE6E797c1CF663618c46052623863baFd23994` (`14,758.39 tUSDG` escrowed in live Sunday weekend swap Tx `0xe87325a5781b6c1d987f0222af175a7f6594543239561f7da6e207685ef8c8cd`)
  - `SessionOracleAdapter`: `0x6EdC5621593ba24A873ec288900C1EaeB203F972`
  - `TimelockedPolicyRegistry`: `0x4DC9F046056664bBc67E4f06a1e7e1E44E8B921D`
  - `SessionLendingOracle`: `0x6620dAD1EEE69368697F61E4E51B9c8EEeb9022e`
- **Target Ecosystem**: Uniswap v4 on Robinhood Chain (`4663` Mainnet / `46630` Testnet), Arbitrum Orbit RWA Chains, Unichain, and Base
- **Governance Context**: Direct technical resolution and standardization of [Uniswap Governance Forum #26297](https://gov.uniswap.org/t/26297) following Proposal #99 (*Protocol Fee Expansion: Robinhood Chain*, >\$1B cumulative swap volume, >99% stock-token DeFi routing share).
- **Funding Tracks Targeted**:
  1. **Uniswap Foundation Open Grants** (Reference Engineering, Calibration Pipeline & Wallet SDK)
  2. **Uniswap Foundation Security Fund (UFSF)** (100% Smart Contract Security Audit Subsidy for v4 `ReturnDelta` Hook & Escrow Vault)
  3. **Uniswap Council (UC) RWA Liquidity Tendering / RFP Standard** (Eligibility baseline for DAO-incentivized tokenized equity pools)

---

## 2. Problem Statement & Why Existing Approaches Fail

Tokenized equities trade `24/7` on Uniswap v4, whereas reference equity exchanges (NYSE/Nasdaq) close for **`65.5 hours`** every standard weekend (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`), **`89.5 hours`** on 3-day holiday weekends, and **`41.5 hours`** on mid-week federal holidays:
- **Squeeze & Retail Wipeout Risk**: Demonstrated by the BONER/HIMS weekend squeeze (`$28.84` Friday NYSE close $\rightarrow$ `$132.64` on-chain peak).
- **Lending Exploit & False Liquidation Risk**: Manipulators can pump spot without selling to borrow stablecoins against inflated collateral, while stale Friday prints (`~0.5%` NVDA reopen gap) risk wrongful liquidations.
- **Why Router Wrappers & Brute-Force Hard Price Caps Fail**:
  1. External `GuardedSwapRouter` wrappers are trivially bypassed via direct `PoolManager.swap()` or `UniversalRouter` calls.
  2. Brute-force hard price collars (`revert` outside `±X%`) cause total liquidity blackouts during genuine weekend macro news.
  3. Timelocks shorter than `90 hours` (or ungoverned venue parameters) permit mid-weekend silent parameter relaxation before Monday `09:30 ET` reopen.

---

## 3. Technical Innovation (Audited V2.1 Reference Suite)

1. **Pool-Native Non-Bypassable v4 Hook (`SessionAwarePricingHook.sol`)**:
   - Continuous `24/7` price discovery via bidirectional (`±safeBand`) post-impact deviation + pool-isolated virtual inventory (`L / sqrtP`) surge LP fees (`OVERRIDE_FEE_FLAG`), paired with an upward (`+safeBand`) opt-in retail soft guardrail and EIP-1153 transient-storage oversell-split enforcement.
   - Native **`afterSwapReturnDelta` Contingent Seller Excess Escrow**: Freezes `75%–80%` of unverified off-hours net post-fee seller windfalls above `safeCeiling` until Monday's latched `09:30 ET` NYSE open print.
2. **Dual-Bound Zero-Insolvency 16-Bracket Vault (`EscrowSettlementVault.sol`)**:
   - `O(16)` constant-gas settlement anchored to immutable `anchorClosePriceWad` with anti-JIT `poolManager.donate()` LP recovery (`65%+`) and locked-share buyer regressive relief (`35%`, immune to Sybil token cycling and flash-loan claim bypasses, with voluntary early stock withdrawal).
3. **Year-Bound Clock & One-Way High-Depth Witness (`SessionOracleAdapter.sol` & `NYSECalendar.sol`)**:
   - Multi-year US Eastern DST + NYSE holiday/early-close bitmaps, persistent `09:30 ET` reopen print latching, Reopen Fresh-Print Gate, and one-way high-TVL (`>= $5M`) cross-chain TWAP verification.
4. **Dual-Ticker Lending Isolation (`SessionLendingOracle.sol`)**:
   - Isolates collateral valuation from weekend DEX spot bubbles while capping off-hours liquidation grace (`<= 3%`, `<= 95%` LTV ceiling) so underwater `24/7` crypto collateral crashes remain safely liquidatable.
5. **96-Hour Timelocked Governance & ERC-7751 Wallet SDK**:
   - `TimelockedPolicyRegistry` (`>= 96h` delay + Regular-Open execution gate + one-way guardian ratchet with public `isEmergencyOverride` bit) and zero-dependency TypeScript ERC-7751 `WrappedError` decoder SDK.

---

## 4. Milestones, Deliverables & Budget Request

| Milestone | Scope & Verifiable Deliverables | Timeline | Requested UF Grant |
|---|---|---|---:|
| **M1: Core v4.1 Standard, 2,004-Closure Calibrator & SDK** *(Completed)* | Full Solidity v4 contracts (`10/10` adversarial & multi-decimal Foundry tests), 12-asset 3-year empirical calibrator (`2,004` closures), ERC-7751 Wallet SDK (`3/3` tests), Robinhood Testnet (`46630`) deployment & RFC. | Week 1–2 | \$25,000 |
| **M2: External Audit (via UFSF) & Stream Connectors** | Production connectors for Chainlink Data Streams (`marketStatus`) & Pyth Equities; formal third-party audit of `afterSwapReturnDelta` escrow & `donate()` invariants. | Week 3–6 | \$30,000 *(+ UFSF Audit Subsidy)* |
| **M3: Robinhood Chain Mainnet (`4663`) Pilot & Wallet Rollout** | Mainnet deployment across top RWA equity pairs (`NVDA`, `TSLA`, `SPY`, `AAPL`, `HIMS`); SDK integration for GemWallet, Uniswap Interface & Morpho/Aave curators; live monitoring dashboard. | Week 7–10 | \$30,000 |
| **Total** | **End-to-End Open Public Good Standard for Uniswap v4 RWA Markets** | **10 Weeks** | **\$85,000 + UFSF Audit** |

---

## 5. Proposed DAO RFP Acceptance Criteria (For RWA Incentive Pools)

1. **Pool-Level Enforcement**: Deployed as a `PoolKey.hooks` contract (not a bypassable router).
2. **24/7 Liquidity Continuity**: Must preserve continuous price discovery when informed traders opt in or verified deep witnesses (`TVL >= $5M`) confirm global moves.
3. **ERC-7751 Wallet Decode Compliance**: Must emit typed `SituationCode`, `isEmergencyOverride`, saturated `uint128` price bounds, and `resumeTimestamp`.
4. **Timelock >= 96 Hours + Regular-Session Relaxation Gate**: Parameter relaxations must exceed both `65.5h` standard weekends and `89.5h` 3-day holiday weekends and execute only during active regular sessions.
5. **Public Empirical Calibration**: Parameters must publish historical exceedance rates across `>= 150` multi-day closure observations per asset tier.
