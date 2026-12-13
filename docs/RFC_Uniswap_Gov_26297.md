# Uniswap Governance Forum #26297 Reply & Standalone RFC Specification (V2.1 Audited)

---

## Part 1: Ready-to-Post Technical Reply for `gov.uniswap.org/t/26297`

> **Target Thread**: `[Discussion] Should v4 hooks on Robinhood Chain standardize session-aware pricing?` (`https://gov.uniswap.org/t/26297`)

### Draft Reply

Thanks @Trisara for surfacing the BONER/HIMS weekend dislocation (`$28.84` NYSE Friday close $\rightarrow$ `$132.64` on-chain squeeze) and to @martineza79, @Anzus_GemWallet, and @damianocorliss87 for identifying the exact requirements separating a single-team adapter from a credible **Uniswap v4 Hook Standard**.

We built, empirically calibrated (`12` core tokenized equities $\times$ `167` multi-day weekend & federal holiday closures = **`2,004` historical close-to-reopen observations**), adversarially audited, and open-sourced a complete native Uniswap v4 reference implementation addressing four structural gaps in external router collars:

#### 1. Why a Router Collar (`GuardedSwapRouter`) & Hard Price Cap Fall Short
1. **Bypassability**: In Uniswap v4's singleton `PoolManager`, any searcher or aggregator calling `PoolManager.swap()` or `UniversalRouter` directly bypasses an external `GuardedSwapRouter`. Protection **must** live on `PoolKey.hooks`.
2. **Liquidity Blackout of Brute-Force Hard Caps**: A hard `±X%` revert wall kills legitimate `24/7` on-chain price discovery—the primary reason tokenized equities trade on-chain. Once weekend macro news shifts fair value past `+X%`, a hard collar drains one side of the band and freezes trading for the remainder of the **`65.5h` regular NYSE weekend closure** (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`, or **`89.5h`** on 3-day holiday weekends).

#### 2. Non-Brute-Force V2.1 Architecture: Elastic Surge + `afterSwapReturnDelta` Contingent Seller Escrow
Instead of freezing weekend markets with a hard price ceiling, our v4 hook (`AFTER_INITIALIZE | BEFORE_ADD_LIQUIDITY | BEFORE_REMOVE_LIQUIDITY | BEFORE_SWAP | AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA`) targets **unverified off-hours windfall extraction**:

- **Zero-Escrow Safe Band (`safeBandBps`)**: Calibrated at each asset's empirical `P98` multi-day closure gap (`3.00%–3.50%` for index ETFs up to `7.50%–11.50%` for high-beta/crypto-proxy equities). Over **~97.6%–98.2% of historical closures**, swaps execute with zero escrow and standard fees.
- **Bidirectional Elastic Surge Fee (`±safeBand`) + Upward Soft Guardrail (`+safeBand`)**:
  - `beforeSwap` computes an **Elastic Surge LP Fee** symmetrically (`±safeBand`) from estimated post-impact price deviation and pool-isolated virtual stock inventory depletion (`L / sqrtP`).
  - If off-hours spot exceeds `+safeBand` (`safeCeiling`), uninformed buys with empty `hookData` receive an ERC-7751 typed prompt (`OFF_HOURS_SOFT_GUARD_CONFIRM`). Traders explicitly setting `confirmOffHoursPremium = true` in `SwapHookData(address beneficiary, bool confirmOffHoursPremium, bool lockForBuyerProtection)` continue trading continuously.
- **16-Bracket Contingent Seller Excess Escrow (`afterSwapReturnDelta`)**: When a holder sells into an off-hours spike above `safeCeiling` to extract cash, `afterSwapReturnDelta` releases `safeCeiling + (20%–25%)` immediately (preserving stabilizing sell-side incentives) and locks **`75%–80%` of net post-fee excess proceeds** in `EscrowSettlementVault` across **16 progressive price brackets** anchored to `closePriceWad`, settled against Monday's latched `09:30 ET` NYSE reopen print (`P_open`):
  - **Real Price Discovery (`P_sell <= P_open`)**: `100%` of escrowed proceeds unlock to the seller.
  - **Fake Weekend Squeeze (`P_sell > P_open`)**: The unbacked bubble segment above `P_open` is slashed in `O(16)` constant gas with dual-bound zero-insolvency guarantees—**`65%+`** is donated back to active LPs via native `poolManager.donate()` (protected against same-block JIT LP sniping), and **`35%`** funds regressive, price-tiered relief (`50%` max recovery in mild bands stepping down to `15%` in extreme FOMO bands) for buyers who locked shares through reopen.
- **One-Way High-Depth Cross-Chain Witness**: External chains never move our anchor when local price is calm. Only during a local upward rally do we consult fresh cross-chain TWAPs with verified depth (`TVL >= $5M–$10M`), raising the freeze floor if global markets confirm a real move while rejecting thin-pool spoofing.
- **Dual-Ticker Lending Isolation (`SessionLendingOracle`)**: Prevents *"pump spot without selling, then borrow cash against `$132` collateral"* exploits by isolating off-hours lending valuations to verified close bounds, while capping the off-hours liquidation grace buffer (`<= 3%` and `<= 95%` effective LTV) so `24/7` crypto collateral crashes remain safely liquidatable.

#### 3. Direct Answers to @martineza79, @Anzus_GemWallet, and @damianocorliss87

1. **Empirical Calibration (@martineza79, Post #4)**: Trailing 3-year (`N = 167` weekends & federal holidays per ticker = `2,004` total closures) close-to-reopen gap distributions:

| Ticker | Tier | P50 Gap | P95 Gap | P98 Gap | P99 Gap | Calibrated `safeBand` (Fee `±` / Escrow `+`) | Historical Exceedance | Escrow Ratio |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **SPY** | Index ETF | 0.33% | 1.46% | 2.76% | 3.46% | **3.00%** | 2.40% | 75% |
| **QQQ** | Index ETF | 0.49% | 1.78% | 3.45% | 4.39% | **3.50%** | 2.40% | 75% |
| **AAPL** | Mega Cap | 0.46% | 2.51% | 4.93% | 6.42% | **5.00%** | 2.40% | 75% |
| **NVDA** | High Beta | 1.12% | 4.29% | 7.27% | 13.07% | **7.50%** | 1.80% | 80% |
| **TSLA** | High Beta | 1.37% | 6.45% | 8.23% | 10.08% | **8.25%** | 2.40% | 80% |
| **HIMS** | High Beta | 1.47% | 6.41% | 8.98% | 23.38% | **9.00%** | 2.40% | 80% |
| **COIN** | Crypto Beta | 1.84% | 5.68% | 7.62% | 9.68% | **7.75%** | 1.80% | 80% |
| **MSTR** | Crypto Beta | 2.27% | 8.99% | 11.38% | 15.56% | **11.50%** | 1.80% | 80% |

*(Replaying the BONER/HIMS `$28.84 -> $132.64` squeeze against a 10,000-share peak dump retains **`$397,920`** in `beforeSwap` dynamic LP surge fees plus **`$491,299.20`** in `afterSwapReturnDelta` escrow—delivering **`$717,264.48`** total LP protection and **`$171,954.72`** locked-buyer relief upon Monday's `$29.10` NYSE reopen, while capping borrow collateral valuation at **`$26.2444`**.)*

2. **ERC-7751 Wallet Error Unwrapping (@Anzus_GemWallet, Post #6)**: Because `v4-core` (`CustomRevert.sol`) wraps hook reverts inside **ERC-7751 `WrappedError(address target, bytes4 selector, bytes reason, bytes details)`** (`0x90bfb865`), our standard defines a fixed-size inner error `SessionPolicyBlocked(uint8 situationCode, bool isEmergencyOverride, uint128 currentPriceWad, uint128 boundPriceWad, uint40 resumeTimestamp)` (`0xbf5cf8ca`) and ships a zero-dependency TypeScript unwrapper SDK rendering exact reopen times (`Mon 09:30 ET`) or `"Pending announcement"` plus 1-tap `SwapHookData` opt-in.
3. **Cryptographic Enforcement of "No Silent Mid-Crisis Changes" (@damianocorliss87, Post #9)**: Note that while a 24/5 stream pauses for ~37.7h, the actual NYSE regular weekend spans **`65.5 hours`** (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`) and a 3-day holiday weekend spans **`89.5 hours`**. Accordingly, `TimelockedPolicyRegistry` enforces a **`>= 96 hour` (4-day) timelock** *plus* a **Regular-Session Open Execution Gate** on any parameter relaxation. The guardian possesses only a **one-way safety ratchet** (tightening bands or raising escrow while auto-purging looser queued updates) that flips an on-chain `isEmergencyOverride = true` bit surfaced directly inside wallet ERC-7751 payloads.

We propose advancing this into a formal **Uniswap v4 RWA Session-Aware Hook Standard & RFP** for Robinhood Chain and Arbitrum Orbit RWA deployments. Full open-source reference contracts (`10/10` Foundry adversarial, solvency & multi-decimal tests passing), Python calibrator (`2,004` closure observations), and ERC-7751 Wallet SDK are available for community review at:
- **GitHub Repository**: https://github.com/wuhuplus-svg/uniswap-session-pricing

---

## Part 2: Standalone `[RFC]` Draft — Standardizing Session-Aware v4 Hooks for Tokenized Equities

### Title
`[RFC] Uniswap v4 Session-Aware Pricing & Contingent Escrow Hook Standard for RWA Equities`

### Reference Implementation
- **Open-Source Repository (MIT)**: https://github.com/wuhuplus-svg/uniswap-session-pricing

### Specification Highlights
1. **Mandatory Hook Flags**: `AFTER_INITIALIZE | BEFORE_ADD_LIQUIDITY | BEFORE_REMOVE_LIQUIDITY | BEFORE_SWAP | AFTER_SWAP | AFTER_SWAP_RETURNS_DELTA`.
2. **Session Clock State Machine**: Year-bound `NYSECalendar` DST & holiday bitmaps (`REGULAR_OPEN`, `EXTENDED_HOURS`, `CLOSED`, `REOPEN_AWAITING_FEED`, `REOPEN_DECAY`, `ORACLE_STALE`, `CORPORATE_PAUSED`) with persistent `09:30 ET` reopen print latching.
3. **ERC-7751 Wallet Interoperability**: Standardized `SessionPolicyBlocked` (`0xbf5cf8ca`) inner payload and 96-byte `SwapHookData(address beneficiary, bool confirmOffHoursPremium, bool lockForBuyerProtection)` encoding.
4. **96-Hour Timelocked Governance**: Exceeds both `65.5h` standard weekends and `89.5h` 3-day holiday closures, gated to active regular NYSE sessions for relaxations.
