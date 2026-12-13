# Empirical Weekend & Holiday Reopen Gap Calibration Report (Uniswap #26297 — V2.1)

## 1. Methodology & Directional Mechanics

In [Uniswap Governance Forum #26297](https://gov.uniswap.org/t/discussion-should-v4-hooks-on-robinhood-chain-standardize-session-aware-pricing/26297) (Posts #2–#5), delegates noted that setting off-hours bounds from a single weekend observation (such as NVDA's `0.5%` gap) lacks statistical grounding.

We calibrate our V2.1 Hook across **all multi-day market closures (`delta_days >= 2`)** over the trailing 3 years—including standard `65.5h` NYSE weekends (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`), `89.5h` 3-day holiday weekends, and `41.5h` mid-week federal holidays:
- **Zero-Escrow Safe Band (`safeBandBps`)**: Set at the empirical `P98` closure gap (clamped within per-tier risk bounds: `3.00%–3.50%` for index ETFs up to `7.50%–11.50%` for high-beta/crypto-proxy equities, with `75%–80%` excess escrow ratios).
- **Directional Symmetry vs. Upward Squeeze Escrow**:
  - **Elastic Surge LP Fee (`±safeBandBps`, bidirectional)**: Triggers symmetrically on both upward and downward off-hours deviations plus virtual stock inventory depletion (`L / sqrtP`).
  - **Retail Soft Guardrail & 16-Bracket Seller Excess Escrow (`+safeBandBps`, upward squeeze target)**: Targets upward float-cornering squeezes above `safeCeiling`, locking `75%–80%` of unverified seller windfalls until Monday's verified `09:30 ET` NYSE reopen print.
- **96-Hour Governance Timelock**: Because an NYSE regular weekend spans `65.5h` and a 3-day holiday weekend spans `89.5h`, `TimelockedPolicyRegistry` enforces a **`>= 96h` (4-day) timelock** plus an active regular-session execution gate on any risk relaxation.

## 2. Empirical Weekend & Holiday Reopen Gap Distribution (12 Core Assets, 3-Year Window)

| Ticker | Risk Tier | Data Source | Closures (`N`) | P50 Gap | P90 Gap | P95 Gap | P98 Gap | P99 Gap | Max Gap | Calibrated `safeBand` (Fee `±` / Escrow `+`) | Exceedance Rate | Escrow Ratio |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **SPY** | `TIER_1_INDEX_ETF` | `yahoo_finance_3y_daily` | 167 | 0.33% | 1.10% | 1.46% | 2.76% | 3.46% | 5.00% | **3.00%** (`300 bps`) | 2.40% | 75% |
| **QQQ** | `TIER_1_INDEX_ETF` | `yahoo_finance_3y_daily` | 167 | 0.49% | 1.47% | 1.78% | 3.45% | 4.39% | 7.81% | **3.50%** (`350 bps`) | 2.40% | 75% |
| **AAPL** | `TIER_2_MEGA_CAP` | `yahoo_finance_3y_daily` | 167 | 0.46% | 1.69% | 2.51% | 4.93% | 6.42% | 9.45% | **5.00%** (`500 bps`) | 2.40% | 75% |
| **MSFT** | `TIER_2_MEGA_CAP` | `yahoo_finance_3y_daily` | 167 | 0.46% | 1.55% | 2.05% | 3.04% | 4.47% | 4.73% | **3.25%** (`325 bps`) | 1.80% | 75% |
| **GOOGL** | `TIER_2_MEGA_CAP` | `yahoo_finance_3y_daily` | 167 | 0.63% | 2.24% | 2.78% | 3.87% | 5.75% | 7.16% | **4.00%** (`400 bps`) | 1.80% | 75% |
| **AMZN** | `TIER_2_MEGA_CAP` | `yahoo_finance_3y_daily` | 167 | 0.62% | 1.92% | 2.56% | 5.04% | 6.37% | 9.14% | **5.25%** (`525 bps`) | 2.40% | 75% |
| **META** | `TIER_2_MEGA_CAP` | `yahoo_finance_3y_daily` | 167 | 0.67% | 2.05% | 2.93% | 3.74% | 5.84% | 7.54% | **3.75%** (`375 bps`) | 2.40% | 75% |
| **NVDA** | `TIER_3_HIGH_BETA` | `yahoo_finance_3y_daily` | 167 | 1.12% | 2.88% | 4.29% | 7.27% | 13.07% | 33.07% | **7.50%** (`750 bps`) | 1.80% | 80% |
| **TSLA** | `TIER_3_HIGH_BETA` | `yahoo_finance_3y_daily` | 167 | 1.37% | 3.80% | 6.45% | 8.23% | 10.08% | 11.96% | **8.25%** (`825 bps`) | 2.40% | 80% |
| **HIMS** | `TIER_3_HIGH_BETA` | `yahoo_finance_3y_daily` | 167 | 1.47% | 4.92% | 6.41% | 8.98% | 23.38% | 47.49% | **9.00%** (`900 bps`) | 2.40% | 80% |
| **COIN** | `TIER_4_CRYPTO_BETA` | `yahoo_finance_3y_daily` | 167 | 1.84% | 4.81% | 5.68% | 7.62% | 9.68% | 20.75% | **7.75%** (`775 bps`) | 1.80% | 80% |
| **MSTR** | `TIER_4_CRYPTO_BETA` | `yahoo_finance_3y_daily` | 167 | 2.27% | 6.64% | 8.99% | 11.38% | 15.56% | 27.37% | **11.50%** (`1150 bps`) | 1.80% | 80% |

## 3. Contract-Faithful Stress Replay: BONER / HIMS Weekend Squeeze (`+359.92%`)

- **Friday NYSE Close**: `$28.84` | **Weekend Peak**: `$132.64` (`+359.92%`) | **Monday NYSE Reopen**: `$29.1`
- **Calibrated HIMS Safe Ceiling**: `$31.4356` (`+9.00%`)
- **Outcome Comparison (10,000 HIMS dumped at `$132.64` peak)**:
  - **Unprotected v4 Pool**: Manipulator extracts **`$1,035,400.00`** in unbacked weekend windfall.
  - **V2.1 Elastic Hook + 16-Bracket Escrow**:
    1. `beforeSwap` dynamic surge fee (`30.00%`) retains **`$397,920.00`** directly inside the pool for LPs.
    2. `afterSwapReturnDelta` escrows **`$491,299.20`** (`80%` of net post-fee proceeds above `$31.4356`).
    3. Upon Monday's `$29.1` NYSE open, `100%` of the escrowed bubble is slashed: **`$319,344.48`** is donated to LPs (bringing total LP fee + donate protection to **`$717,264.48`**) and **`$171,954.72`** funds locked-share victim buyer relief.
    4. `SessionLendingOracle` caps weekend borrow collateral valuation at **`$26.2444`** (`-9.00%` haircut off `$28.84` close), blocking any pump-and-borrow exit.

## 4. 16-Bracket Differentiated Settlement Schedule (Anchored to `anchorClosePriceWad`)

| Bracket | Offset Band Above Anchor Close (`anchorClosePriceWad`) | Max Buyer Regressive Recovery Cap | Economic Role |
|---:|---|---:|---|
| `B0` | `+0% -> +5%` | `50%` | Mild off-hours drift; high locked-buyer protection |
| `B1` | `+5% -> +10%` | `48%` | Mild off-hours drift; high locked-buyer protection |
| `B2` | `+10% -> +15%` | `45%` | Mild off-hours drift; high locked-buyer protection |
| `B3` | `+15% -> +25%` | `42%` | Mild off-hours drift; high locked-buyer protection |
| `B4` | `+25% -> +40%` | `38%` | Elevated dislocation; balanced LP + buyer protection |
| `B5` | `+40% -> +60%` | `35%` | Elevated dislocation; balanced LP + buyer protection |
| `B6` | `+60% -> +80%` | `33%` | Elevated dislocation; balanced LP + buyer protection |
| `B7` | `+80% -> +100%` | `30%` | Elevated dislocation; balanced LP + buyer protection |
| `B8` | `+100% -> +130%` | `28%` | Elevated dislocation; balanced LP + buyer protection |
| `B9` | `+130% -> +160%` | `26%` | Elevated dislocation; balanced LP + buyer protection |
| `B10` | `+160% -> +200%` | `24%` | Extreme squeeze zone; anti-gambling heavy self-risk |
| `B11` | `+200% -> +250%` | `22%` | Extreme squeeze zone; anti-gambling heavy self-risk |
| `B12` | `+250% -> +300%` | `20%` | Extreme squeeze zone; anti-gambling heavy self-risk |
| `B13` | `+300% -> +400%` | `18%` | Extreme squeeze zone; anti-gambling heavy self-risk |
| `B14` | `+400% -> +600%` | `16%` | Extreme squeeze zone; anti-gambling heavy self-risk |
| `B15` | `+600% -> +2500%` | `15%` | Extreme squeeze zone; anti-gambling heavy self-risk |
