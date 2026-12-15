# Uniswap v4 Session-Aware Continuous Peer-Correlation Pricing Standard (`#26297` — Audited Zero-Custody V3.1 • Base `8453` & Robinhood `46630`)

Reference implementation, Base `B20` Tokenized Stocks & Morpho lending risk adapter (`ERC-8021` Builder Code `bc_74vt82c6`), US-exchange 30-day ADV & 2-factor Woodbury-Kalman peer-correlation calibrator, ERC-7751 wallet decoder SDK, and governance RFC specifications for **Zero-Custody Session-Aware Tokenized Equity Pricing on Uniswap v4** ([Uniswap Governance Forum #26297](https://gov.uniswap.org/t/discussion-should-v4-hooks-on-robinhood-chain-standardize-session-aware-pricing/26297)).

## Why Zero-Custody V3.1 Exists

Tokenized equities trade `24/7` on-chain (e.g., Robinhood Chain `4663` / Testnet `46630`), while reference U.S. exchanges (NYSE / Nasdaq) close for **`65.5 hours`** every regular weekend (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`) and **`89.5 hours`** on 3-day holiday weekends:
- **External router wrappers (`GuardedSwapRouter`)** can be bypassed by calling `PoolManager` directly.
- **Brute-force hard price collars** halt trading completely (`REVERT`) whenever genuine weekend macro/sector news shifts fair value (such as the real `2026-11-20 -> 2026-11-23` AI sector weekend rally where `NVDA` gapped `+33.07%` and `NBIS` gapped `+35.28%`), while still failing to protect LPs from Monday `09:30:00 ET` opening LVR sniping.
- **Post-trade proceeds escrow** breaks DeFi atomic finality and aggregator composability.
- **Single-stock dynamic fee curves** cannot distinguish a genuine weekend sector rally (`NVDA +33%, CRWV +29%, NBIS +35%`) from an isolated thin-float corner squeeze (`BONER/HIMS $28.84 -> $132.00` while healthcare peers sit at `0%`).

### Core V3.1 Innovations (100% Atomic Finality, Zero Token Custody, $C^\infty$ Continuous)

1. **US-Exchange 30-Day ADV $\times$ Spot-Invariant On-Chain Pool Depth Shrinkage**:
   $$\tilde{w}_j = \underbrace{\frac{\text{ADV}_{j,\text{US-30d}}}{\sum_{m=1}^{N}\text{ADV}_{m,\text{US-30d}}}}_{u_j \text{ (TradFi leadership)}} \cdot \underbrace{\frac{L_j}{L_j + L_0}}_{c_j \text{ (On-chain depth credibility)}}$$
   On-chain wash trading cannot inflate $u_j$ (anchored to NYSE/Nasdaq 30-day dollar volume), while active virtual pool depth $L_j = 2 L_{\text{EMA}} \sqrt{P_{\text{close}}}$ is 100% invariant to spot pumps/dumps and ratchets downward instantaneously on LP withdrawal (`afterRemoveLiquidity`), defeating both flash-LP depth spoofing and thin-pool pseudo-bellwether attacks.
2. **Flash-Loan-Proof ADV-Weighted 2-Factor Woodbury-Kalman Predictor (`SectorCorrelationRegistry.sol`)**:
   Evaluates conditional sector-implied fair return $\hat{r}_i$ and standardized residual $z_i = (r_i - \hat{r}_i)/\sigma_i$ in `O(N)` (`N <= 8`) closed-form `2x2` integer arithmetic (`det >= 1e36` guaranteed by Cauchy-Schwarz; zero matrix inversion loops). Continuous-time piecewise-constant EMAs (`tau = 15 min`) keyed per member to `lastRegularCloseAt` give **strictly `0` weight (`dt == 0`) to same-block flash loans** and preserve weekend crash signals through Monday's `09:30 ET` first-print auction.
3. **$C^\infty$ Softplus Path-Integrated Sigmoid Continuous LP Fee (`ContinuousCurveMath.sol`)**:
   - Exact equilibrium identity: $f(u = 0) \equiv f_{\text{base}}$ (`5.00 bps` via closed-form shift $w_0 = \ln\!\frac{f_{\max}-f_{\text{base}}}{f_{\text{base}}-f_{\min}}$).
   - **Small-weight solo pump (`NBIS +25%`, peers `0%`)**: `558.78 bps` path-avg / `2,806.67 bps` (`28.07%`) marginal fee.
   - **Heavyweight bellwether lead (`NVDA +25%`, small-caps `0%`)**: `99.19 bps` path-avg (`5.63x` gentler) and automatically lifts `NBIS`'s predicted fair price $\hat{P}_{\text{NBIS}}$.
   - **Mean-reversion arbitrage (`u < 0` converging toward close)**: Smoothly discounts toward `1.00 bp` (`0.01%`) to incentivize bubble popping without subsidizing catch-up LVR below `5.00 bps`.
   - **Multi-Tick JIT-Proof Impact & Log-Price Antiderivative Additivity**: `beforeSwap` traverses `TickBitmap` steps via 2-pass net-of-fee `SwapMath.computeSwapStep` capped by flash-loan-proof EMA liquidity (`min(stepLiquidity, emaLiquidity)`), preventing single-tick JIT flash-LP wraps and swap-splitting fee evasion.
   - **100% Aggregator Compatibility**: Empty `hookData` (`""`) **never reverts** during off-hours (`0` halts across `440` real stock-weekend closures; `6.41 bps` median fee; `97.73%` of real weekends `<= 30 bps`). Smart wallets can optionally pass 64-byte `SwapHookData(true, maxAcceptableFeePips)` for human-readable ERC-7751 fee-cap alerts across all session states.
4. **Self-Pump-Immune Lending Oracle (`SessionLendingOracle.sol`)**:
   Evaluates `peerOnlyHatWad` (strictly excluding the target pool itself), freezes stale borrows during `REOPEN_AWAITING_FEED`, and caps off-hours collateral at `min(peerFair, regularClose)` so pumping `HIMS` or `NBIS` `+350%` moves its borrowing collateral price by **`$0.00`**.
5. **96-Hour Timelocked Governance (`TimelockedPolicyRegistry.sol`)**:
   Enforces `>= 96h` timelocks on both pool fee curves and sector basket updates, a complete 13-condition regular-open relaxation gate, immutable post-init wiring, and a one-way emergency guardian ratchet.

---

## Base Network (`8453` / `84532`) — Live Base Mainnet Deployment & `ERC-8021` Attribution

- **Registered Base Builder Code**: `bc_74vt82c6` (`ERC-8021` Schema 0 trailer: `0x62635f37347674383263360b0080218021802180218021802180218021`)
- **Empirical Base Mainnet Market Failure Solved**: On Base Mainnet (`8453`), static `5 bps` `NVDAc/USDC` (`0xd3085c0c2605cef89f02a742acdfac95dca79bcd`) and `AAPLc/USDC` pools hold **`0` liquidity** because static-fee LPs cannot survive 24/7 weekend LVR; 100% of liquidity retreats to static `30 bps` pools (`0x60661b315553eb81872deea9a66d567cf0ccd33b`). V3.1 restores **`5.00 bps`** execution during regular hours and peer-confirmed moves while scaling continuously up to **`50.00%`** against isolated off-hours squeezes across Base's `6`-decimal `USDC` (`currency0`) and `8`-decimal `B20` stock precompiles (`currency1 = 0xb200...`), and protects Base Morpho Blue / Aave stock-backed loans via `SessionLendingOracle`.
- **14 Live Coinbase `B20` Chainlink NAV Feeds Supported Out-of-the-Box**: `NVDAc`, `AAPLc`, `MSFTc`, `GOOGLc`, `AMZNc`, `METAc`, `TSLAc`, `INTCc`, `SNDKc`, `COINc`, `MSTRc`, `CRCLc`, `ANTc`, `SPCXc` (see `contracts/script/DeployBaseStocks.s.sol` and `docs/Base_And_Morpho_Grant_Submission.md`).

### Live Deployment — Base Mainnet (Chain ID `8453`)

Deployed against Base Mainnet's canonical Uniswap v4 `PoolManager` (`0x498581fF718922c3f8e6A244956aF099B2652b2b`) with all 4 OOS-calibrated `B20` Uniswap v4 pools (`NVDAc/USDC`, `INTCc/USDC`, `MSFTc/USDC`, `GOOGLc/USDC`) initialized live and 4 `ERC-8021` (`bc_74vt82c6`) attributed oracle-sync transactions confirmed on-chain:

| Contract / Live Base Mainnet Tx | Address / Tx Hash (`basescan.org`) | Block |
| :--- | :--- | ---: |
| **`SessionAwarePricingHook`** (`CREATE2` flags `0x15C0`, Zero-Custody) | [`0xA59d7e101f3C24030Dc96B624115c147D09215c0`](https://basescan.org/address/0xA59d7e101f3C24030Dc96B624115c147D09215c0) | `70737887` |
| **`SectorCorrelationRegistry`** (4-Stock `B20` OOS Sector Basket, `L0 = $150k`) | [`0x4dAE6E797c1CF663618c46052623863baFd23994`](https://basescan.org/address/0x4dAE6E797c1CF663618c46052623863baFd23994) | `70737823` |
| **`SessionOracleAdapter`** (2026–2027 NYSE Bitmaps + 24h `B20` Chainlink NAVs) | [`0x6EdC5621593ba24A873ec288900C1EaeB203F972`](https://basescan.org/address/0x6EdC5621593ba24A873ec288900C1EaeB203F972) | `70737810` |
| **`TimelockedPolicyRegistry`** (`96h` Timelock + 13-Field Gate) | [`0x4DC9F046056664bBc67E4f06a1e7e1E44E8B921D`](https://basescan.org/address/0x4DC9F046056664bBc67E4f06a1e7e1E44E8B921D) | `70737793` |
| **`SessionLendingOracle`** (`excludeSelf` Isolated Morpho/Aave Collateral Oracle) | [`0x6620dAD1EEE69368697F61E4E51B9c8EEeb9022e`](https://basescan.org/address/0x6620dAD1EEE69368697F61E4E51B9c8EEeb9022e) | `70737838` |
| **4-Asset `BASE_B20_AI_TECH_V31` Sector Basket Init** | [`0x9804ee3a986cff360a33f1463dfb032373a284df0ac85acca105f8cf9a1267e0`](https://basescan.org/tx/0x9804ee3a986cff360a33f1463dfb032373a284df0ac85acca105f8cf9a1267e0) | `70738095` |
| **`ERC-8021` (`bc_74vt82c6`) Attributed Sync — `NVDAc`** | [`0x77c0a70ffd9cc54de671833ffb02da5ccbcc3bc63c68d0c45249a28bfdb4abba`](https://basescan.org/tx/0x77c0a70ffd9cc54de671833ffb02da5ccbcc3bc63c68d0c45249a28bfdb4abba) | `70738321` |
| **`ERC-8021` (`bc_74vt82c6`) Attributed Sync — `INTCc`** | [`0xa6f8dd1d8bc433a4402ffb083fb84f4f550cdbb66192c51aadc40c2a08567b4c`](https://basescan.org/tx/0xa6f8dd1d8bc433a4402ffb083fb84f4f550cdbb66192c51aadc40c2a08567b4c) | `70738343` |
| **`ERC-8021` (`bc_74vt82c6`) Attributed Sync — `MSFTc`** | [`0xf032f346e61ea1a3bbfed3755fa9c1b68f76f3081f4911ac3f3f79b4e76cb652`](https://basescan.org/tx/0xf032f346e61ea1a3bbfed3755fa9c1b68f76f3081f4911ac3f3f79b4e76cb652) | `70738367` |
| **`ERC-8021` (`bc_74vt82c6`) Attributed Sync — `GOOGLc`** | [`0x74958081fd08f7768c2e7f63713df94a9be69906d5b22309fd4a1ff65cbcbc0d`](https://basescan.org/tx/0x74958081fd08f7768c2e7f63713df94a9be69906d5b22309fd4a1ff65cbcbc0d) | `70738382` |

---

## Live Deployment — Robinhood Chain Testnet (Chain ID `46630`)

Interactive Simulator & Wallet ERC-7751 Decoder: **https://wuhuplus-svg.github.io/uniswap-session-pricing/**

Deployed against the canonical Uniswap v4 `PoolManager` (`0x8366a39CC670B4001A1121B8F6A443A643e40951`) and verified on-chain with live `tNBIS` + `tNVDA` AI Compute sector peer-correlation swaps (`$0.00` held/escrowed funds, 100% atomic finality):

| Contract / Live Transaction | Address / Tx Hash (`explorer.testnet.chain.robinhood.com`) | Block |
| :--- | :--- | ---: |
| **`SessionAwarePricingHook`** (`CREATE2` flags `0x15C0`, Zero-Custody) | [`0x74F38d293ceA8f5C41Ef0157BD2Fb974a0ff95c0`](https://explorer.testnet.chain.robinhood.com/address/0x74F38d293ceA8f5C41Ef0157BD2Fb974a0ff95c0) | `165120853` |
| **`SectorCorrelationRegistry`** (`2x2` Woodbury-Kalman Peer Predictor) | [`0xFafF1E212Ff537cfdBA50b39C204e48000d0aBEd`](https://explorer.testnet.chain.robinhood.com/address/0xFafF1E212Ff537cfdBA50b39C204e48000d0aBEd) | `165120763` |
| **`SessionOracleAdapter`** (2026–2027 NYSE Bitmaps + Reopen Latch) | [`0x9E32b8c63fE4f54F506704243a851EF3a65917b1`](https://explorer.testnet.chain.robinhood.com/address/0x9E32b8c63fE4f54F506704243a851EF3a65917b1) | `165120734` |
| **`TimelockedPolicyRegistry`** (`96h` Timelock + 13-Field Gate) | [`0xF28680Cd17Bd20b7eF50977E1e1e7313021ADbd1`](https://explorer.testnet.chain.robinhood.com/address/0xF28680Cd17Bd20b7eF50977E1e1e7313021ADbd1) | `165120712` |
| **`SessionLendingOracle`** (`excludeSelf` Isolated Collateral Oracle) | [`0x01f099358fE1CBe1453e37d2c13b33ADca3A3322`](https://explorer.testnet.chain.robinhood.com/address/0x01f099358fE1CBe1453e37d2c13b33ADca3A3322) | `165120784` |
| **Live `tNBIS + tNVDA` AI Sector Basket Init** | [`0x93ea3084b8e711de277dca6d1efa6f39a0fb45a42e0825aa277facba1d6e06d0`](https://explorer.testnet.chain.robinhood.com/tx/0x93ea3084b8e711de277dca6d1efa6f39a0fb45a42e0825aa277facba1d6e06d0) | `165121631` |
| **Live Off-Hours `tNBIS` Solo Pump Swap** (`$84.29 -> $124.42`, `0` Escrow) | [`0xa73449e46171998a7d64e2eb482c9dc6ba091a565bcbe7b3871309f2e27e9bee`](https://explorer.testnet.chain.robinhood.com/tx/0xa73449e46171998a7d64e2eb482c9dc6ba091a565bcbe7b3871309f2e27e9bee) | `165121697` |

*(In the live Robinhood Testnet off-hours execution while `tNVDA` (`93.79%` ADV weight) sat at `$127.53` (`0%`), pumping `tNBIS` from `$84.29` to `$124.42` yielded a sector-predicted fair price of **`$87.23`** (`z = +8.90σ`), escalated the marginal buy fee to **`49.625%`** (`496,250 pips`), discounted mean-reversion sells to **`1.00 bp`** (`100 pips`), held **`$0.00`** in escrow, and kept `SessionLendingOracle` collateral valuation completely isolated at **`$80.0755`**.)*

---

## Repository Structure

- `contracts/` — Foundry Solidity suite built on `Uniswap/v4-core` (`Solc 0.8.26`, `cancun` EVM, `via_ir = true`):
  - `src/SessionAwarePricingHook.sol` — Zero-custody, zero-LP-lockup v4 Hook (`afterInitialize | afterAddLiquidity | afterRemoveLiquidity | beforeSwap | afterSwap`, flags `0x15C0`, all return-delta flags `false`)
  - `src/oracle/SectorCorrelationRegistry.sol` — 8-asset bit-packed cross-block EMA & `2x2` Woodbury-Kalman peer predictor
  - `src/libraries/ContinuousCurveMath.sol` & `src/libraries/SessionPriceMath.sol` — Full-`uint256` `lnWad`, `expWad`, `softplusWad`, spot-invariant virtual TVL, and multi-tick `SwapMath` post-price simulator
  - `src/oracle/SessionOracleAdapter.sol` & `src/libraries/NYSECalendar.sol` — Multi-year US Eastern DST + holiday bitmaps & `09:30 ET` reopen print latching
  - `src/lending/SessionLendingOracle.sol` — Self-pump-immune peer-isolated lending valuation & 95%-capped liquidation guard
  - `src/TimelockedPolicyRegistry.sol` — 96h timelock, regular-open relaxation gate & one-way guardian ratchet
- `calibration/` — Empirical US equity (`NBIS` AI Compute basket & `HIMS` Digital Health basket) 30-day ADV & ADV-weighted 2-factor covariance calibrator (`440` + `432` stock-weekend closures)
- `sdk/` — Zero-dependency TypeScript/ESM ERC-7751 `WrappedError` decoder, 64-byte opt-in `SwapHookData` encoder, `predictPeerReturn2x2`, and Softplus continuous fee simulator (`0-pip` Solidity parity)
- `web/` — Zero-dependency interactive browser simulator for the `2x2` Woodbury-Kalman peer predictor, Softplus continuous fee curve, and ERC-7751 wallet decoder
- `docs/` — Governance `#26297` `[RFC]`, UFSF / Security Audit Proposal, and Business Playbook

---

## Quick Verification

```bash
# 1. Smart Contract Adversarial, JIT Flash-LP, Base 6/8-dec B20 & ERC-8021 Tests (18/18 tests + Base Mainnet fork)
cd contracts && forge test -vv
forge test --match-contract BaseB20StocksIntegrationTest --fork-url https://mainnet.base.org -vv

# 2. US-Exchange 30d ADV & 440-Weekend Peer-Correlation Calibration Verifier
cd .. && python3 calibration/gap_calibrator.py --verify

# 3. Wallet ERC-7751 Decoder, Base ERC-8021 Builder Code & Softplus SDK Tests (5/5 tests)
cd sdk && npm test
```
