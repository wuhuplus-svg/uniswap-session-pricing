# Uniswap #26297 V3.1 Empirical Calibration Report — ADV-Weighted Peer Prediction & Softplus Continuous Fee

## 1. Zero-Custody Continuous Architecture Summary
- **Zero Custody & Atomic Finality**: 0% seller proceeds held back, `afterSwapReturnDelta = false`, 0 reverts on empty `hookData`.
- **US-Exchange 30-Day ADV × Spot-Invariant Pool Depth Shrinkage**: $\tilde{w}_j = u_{j,\text{US-30d}} \cdot \frac{L_j}{L_j + L_0}$ ($L_0 = \$1,000,000$).
- **ADV-Weighted 2-Factor Woodbury-Kalman Predictor + $C^\infty$ Softplus Path Integral**: Exact equilibrium $f(0) = 5.00\text{ bps}$, asymptotic floor $1.00\text{ bp}$, smooth ceiling $50.00\%$, log-price Softplus antiderivative additivity + 2-pass net-of-fee `SwapMath` convergence.

## 2. Calibrated AI Cloud & Compute Sector (`0xa8100e9b48e45792542a1595f2f560b4983fecd0a09f7c32989a13a09b87fe54`)
- Sample: `251` NYSE/NASDAQ trading days, `55` weekend/holiday closures (`440` stock-weekend observations).
- Normal Trading Guarantee: **`0` market halts (`0.0%`)**, median weekend fee **`6.41 bps`**, mean **`8.4 bps`**, **`97.73%`** of real weekends `<= 30 bps`.

| Ticker | US Close | US 30d ADV | ADV Share `u_j` | Self-Credibility `H_ii` | Weekend Gap Vol | `residScaleSigma` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `NBIS` | $84.29 | $3,397.7M | 3.29% | 2.4% | 5.54% | 3.99% |
| `CRWV` | $40.75 | $3,188.8M | 3.08% | 2.0% | 4.74% | 3.45% |
| `APLD` | $10.66 | $427.3M | 0.41% | 0.1% | 4.19% | 3.02% |
| `SMCI` | $21.58 | $1,158.7M | 1.12% | 0.3% | 3.64% | 3.04% |
| `NVDA` | $127.53 | $51,286.0M | 49.61% | 52.0% | 4.32% | 2.99% |
| `AMD` | $420.28 | $19,015.9M | 18.39% | 20.2% | 3.06% | 2.31% |
| `AVGO` | $350.80 | $10,547.6M | 10.20% | 10.2% | 1.99% | 1.59% |
| `MSFT` | $439.91 | $14,359.9M | 13.89% | 14.7% | 1.24% | 1.06% |

## 3. Weight Asymmetry & Manipulation Economics Benchmarks
- **Small-Weight `NBIS` (`3.29%` US ADV, `H_ii = 2.36%`) `+25%` Solo Pump**: Path-Avg Fee = **`558.78 bps`**, End Marginal Fee = **`2806.67 bps`**.
- **Heavy-Weight `NVDA` (`49.61%` US ADV, `H_ii = 51.98%`) `+25%` Bellwether Lead**: Path-Avg Fee = **`99.19 bps`**, End Marginal Fee = **`457.22 bps`**.
- **`#26297` `HIMS` (`$28.84 -> $132.00`) Squeeze on `$400k` Pool**: Path-Avg Fee = **`39.71%`**, burning **`$150,073.85`** of attacker capital directly into passive LP fees (vs `$167` on a static `5 bps` pool).
