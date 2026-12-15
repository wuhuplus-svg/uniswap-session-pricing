# Base 24/7 Tokenized Stocks (`B20`) & Morpho Blue Grant Submission Dossier (Audited V3.1)

## 1. Base Integration Identity & `ERC-8021` Attribution

- **Project Name**: `Session-Aware Pricing & EquityGuard (V3.1 Zero-Custody)`
- **Lead Builder**: Tangjie Wang (`wuhuplus@gmail.com` | X: `@BullDemonBro` | Telegram: `@zhonyuan_lang` | GitHub: `wuhuplus-svg`)
- **Registered Base Builder Code**: `bc_74vt82c6` (Wallet: `0x4219fbAa41c1D00Dbbfb5444ffA006F425A0fC8f`)
- **`ERC-8021` Schema 0 Canonical Data Suffix**:
  `0x62635f37347674383263360b0080218021802180218021802180218021`
- **Live Interactive Base (`8453`) + Robinhood (`46630`) Terminal**:
  https://wuhuplus-svg.github.io/uniswap-session-pricing/
- **Open-Source Repository**:
  https://github.com/wuhuplus-svg/uniswap-session-pricing

---

## 2. Empirical Problem Measured Live on Base Mainnet (`8453`)

Coinbase Tokenized Stocks on Base (`B20` precompiles `0xb200...`, `8` decimals, paired with Base `USDC` `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`, `6` decimals) trade and serve as borrowing collateral **24/7**, while NYSE and Nasdaq close for **65.5 hours** every weekend (and **89.5 hours** on 3-day holiday weekends):

1. **Static-Fee LP Retreat on Base Mainnet**:
   - `NVDAc / USDC` `5 bps` Uniswap pool (`0xd3085c0c2605cef89f02a742acdfac95dca79bcd`): **`0` active liquidity** — LPs cannot survive 24/7 off-hours LVR and Monday `09:30 ET` opening gap sniping at a static `5 bps` fee.
   - `NVDAc / USDC` `30 bps` Uniswap pool (`0x60661b315553eb81872deea9a66d567cf0ccd33b`): **`215,262,532,608` active liquidity** (and `AAPLc / USDC` `30 bps` `0x97f35d1e92795327614be000cd18cba1be2c1931`: **`98,248,325,846` active liquidity**, `5 bps` = `0`).
   - Result: Regular-hours Base stock traders pay **`6x` higher fees (`30 bps` vs `5 bps`)**, while LPs remain under-protected whenever a weekend gap exceeds `0.30%`.
2. **24/7 Stock-Backed Lending Risk (Morpho Blue & Aave on Base)**:
   - Using raw off-hours DEX spot allows an attacker to corner a thin stock pool over the weekend to inflate borrowing power.
   - Freezing at Friday's `16:00 ET` close ignores real weekend sector selloffs and leaves a dangerous Monday `09:30 ET` stale-feed window before the first regular-hours print arrives.

---

## 3. What Our Base-Native V3.1 Architecture Ships

- **Zero-Custody $C^\infty$ Continuous Peer-Correlation Uniswap v4 Hook (`0x15C0`)**:
  - Quotes **`5.00 bps`** during regular US market hours and peer-confirmed sector moves (`NVDAc`, `MSFTc`, `GOOGLc`, `AAPLc` moving together), while smoothly escalating along a Softplus path-integrated Sigmoid curve up to **`50.00%`** against isolated off-hours thin-pool squeezes (`INTCc`, `MSTRc`, `CRCLc`).
  - Native **`6`-decimal `USDC` (`currency0`) / `8`-decimal `B20` Stock (`currency1`)** precision (`0` rounding/overflow drift) + **`B20` corporate-action multiplier awareness** (`GOOGLc` dividend reinvestment multiplier `~1.00084753`, `SNDKc` `8x` split multiplier).
- **Self-Pump-Immune `SessionLendingOracle` for Morpho Blue & Aave on Base**:
  - Evaluates `excludeSelf = true` `2x2` Woodbury-Kalman peer-implied returns (`$0.00` collateral inflation from self-pumps), applies `min(peerFair, regularClose) * (1 - haircut)` during off-hours, and enforces a fail-closed borrow freeze during Monday `09:30 ET` `REOPEN_AWAITING_FEED`.
- **End-to-End `ERC-8021` (`bc_74vt82c6`) Attribution**:
  - Built directly into `@uniswap-session-pricing/wallet-sdk` (`encodeErc8021DataSuffix`, `appendErc8021BuilderCode`, `decodeErc8021DataSuffix`), verified against `ox/erc8021` test vectors and Foundry EVM swaps (`18/18` offline tests + `3/3` live Base Mainnet `8453` fork tests passing).

---

## 4. Ready-to-Submit Copy — Base Builder Grants / Friday Office Hours / Stocks Maxxing

- **1-2 Sentence Pitch**:
  > Zero-custody Uniswap v4 session-aware dynamic fee hook and self-pump-immune Morpho/Aave lending oracle for Coinbase `B20` Tokenized Stocks on Base (`NVDAc`, `AAPLc`, `MSFTc`, `TSLAc`, `COINc`), eliminating the 24/7 weekend LVR tax so Base stock pools can quote `5 bps` during market hours instead of static `30 bps` while protecting stock-backed loans from off-hours manipulation.
- **Focus Areas**: `Tokenized stocks and real-world assets` + `Lending, credit, and yield`
- **Current Stage**: `Live product on Base Mainnet (8453)` (Audited V3.1 zero-custody contracts live on Base Mainnet: Hook `0xA59d7e101f3C24030Dc96B624115c147D09215c0`, SectorRegistry `0x4dAE6E797c1CF663618c46052623863baFd23994`, SessionOracleAdapter `0x6EdC5621593ba24A873ec288900C1EaeB203F972`, TimelockedPolicyRegistry `0x4DC9F046056664bBc67E4f06a1e7e1E44E8B921D`, SessionLendingOracle `0x6620dAD1EEE69368697F61E4E51B9c8EEeb9022e`; 4 initialized `B20` Uniswap v4 pools + 4 confirmed `ERC-8021` `bc_74vt82c6` sync txs `0x77c0a70f...abba`, `0xa6f8dd1d...7b4c`, `0xf032f346...b652`, `0x74958081...bc0d`; `18/18` Foundry tests & `5/5` SDK tests passing)
- **Does your project have a token?**: `No` (`Entry type: Build New — Programmable Stock Markets`)

---

## 5. Ready-to-Post Draft — Morpho Governance Forum (`[RFC] Grant Request`)

**Title**: `[RFC] EquityGuard Grant Request: Open RWA Session-Gap Monitor & Self-Pump-Immune Oracle Reference for Tokenized-Stock Markets on Base`

```markdown
**Project Title:** EquityGuard — Open RWA Session-Gap Monitor & Self-Pump-Immune Oracle Reference for Morpho Tokenized-Stock Markets on Base

**Organization name:** EquityGuard (independent one-person research & engineering project by Tangjie Wang)

**Organization website and/or social media links:**
- Live Interactive Base (8453) & Robinhood (46630) Terminal: https://wuhuplus-svg.github.io/uniswap-session-pricing/
- Open-Source Contracts, Calibrator & SDK (MIT): https://github.com/wuhuplus-svg/uniswap-session-pricing
- Companion Cross-Chain RWA Telemetry MCP: https://github.com/wuhuplus-svg/equity-guard-mcp
- X: https://x.com/BullDemonBro | Forum handle: @Darkjacob

**About us + prior experience:**
EquityGuard is an independent quantitative DeFi infrastructure project focused on 24/7 tokenized equity market microstructure and lending safety. This proposal grew directly out of the Collateral Transparency discussion (Topic #2301, Post #62), where @mat and @9992D highlighted how primary-market closures (`oracle_frozen` windows across 65.5h weekends and 89.5h holiday closures) create structural gap risk for RWA lending markets.

**What is live today:**
1. **Empirical 55-Closure US Equity Gap Dataset & Calibrator (`calibration/`):** 1-year OHLCV and 30-day NYSE/Nasdaq dollar-volume (`ADV_30d`) calibration across 440+ stock-weekend closures, quantifying exact gap tails (`NVDA` +33.07% / `NBIS` +35.28% Nov 20–23 sector gap vs. isolated thin-pool squeezes).
2. **Audited V3.1 Zero-Custody Reference Suite (`contracts/` & Base Mainnet `8453` Fork Verified):**
   - `SessionLendingOracle.sol`: Evaluates `excludeSelf = true` 2-factor Woodbury-Kalman cross-sectional peer predictions weighted by `US_30d_ADV * (L_j / (L_j + $1M))`, ensuring a +350% weekend self-pump on an isolated stock pool inflates its borrowing collateral price by `$0.00`, while propagating genuine sector-wide drawdowns and freezing stale-price borrows during the Monday `09:30 ET` `REOPEN_AWAITING_FEED` window.
   - Live browser telemetry bench reading all 14 Coinbase `B20` Tokenized Stock Chainlink NAV feeds (`NVDAc`, `AAPLc`, `MSFTc`, `GOOGLc`, `TSLAc`, `INTCc`, `COINc`, `MSTRc`, etc.) and Base DEX liquidity directly from Base Mainnet (`8453`).

**Complementary Scope (Zero Overlap with Existing Monitors):**
- @mat's monitor covers Ethereum and Arbitrum liquidation episodes, and @Dimanoshe's Underkeel (#2534) measures general spot exit depth on Base via KyberSwap/RFQ snapshots.
- EquityGuard focuses exclusively on **tokenized equities (`B20` stocks on Base)** where the primary reference market closes every night and weekend: tracking NAV-vs-DEX off-hours divergence, `B20` corporate-action multipliers (splits/dividends), Monday `09:30 ET` reopen latency, and `LLTV` / haircut survival bounds under historical weekend gap distributions.

**Leading Contributor:** Tangjie Wang (`@Darkjacob`)

**Requested budget:** `12,000 MORPHO` (or `$8,000 USDC` equivalent), paid per MIP-93 (`20%` upfront, `20%` on Milestone 1, `60%` on Milestone 2).

**Scope of Work & Milestones:**
- **Milestone 1 (Weeks 1–3) — Continuous Base `B20` Stock Gap & Reopen Episode Recorder:**
  - Automated 15-minute public JSON/Parquet snapshots (committed to GitHub, CC-BY-4.0 compatible with `morpho-liquidation-records` `data/rwa-oracle-gaps/`) tracking all 14+ Coinbase `B20` tokenized stocks on Base: Chainlink NAV vs. onchain DEX mid/exit depth across regular, extended, weekend, and Monday `09:30 ET` reopen transitions, plus `B20` multiplier changes.
- **Milestone 2 (Weeks 4–6) — Curator `LLTV` Stress-Tester & Per-Market Atom/JSON Alert Feed:**
  - Open curator dashboard and per-asset Atom/JSON alert feed flagging when off-hours DEX divergence exceeds liquidation incentive break-even, when `oracle_frozen` duration exceeds holiday thresholds, or when peer-implied fair value drops >5% below frozen Friday close.
```
