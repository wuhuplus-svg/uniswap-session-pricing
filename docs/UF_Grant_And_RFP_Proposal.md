# Security Audit & Ecosystem Proposal — Zero-Custody Session-Aware Continuous Peer-Correlation Hook (`#26297` V3.1)

## Executive Overview

- **Project**: `Uniswap v4 Session-Aware Continuous Peer-Correlation Pricing Hook & RWA Lending Oracle (V3.1)`
- **Open-Source Reference Repository (MIT)**: https://github.com/wuhuplus-svg/uniswap-session-pricing
- **Architecture**: **100% Zero-Custody / Atomic Finality** (`afterSwapReturnDelta = false`, zero seller proceeds withheld, zero LP withdrawal lockups, `0x15C0` zero-custody hook permissions: `afterInitialize | afterAddLiquidity | afterRemoveLiquidity | beforeSwap | afterSwap`).
- **Live Robinhood Chain Testnet (`46630`) V3.1 Deployment** (Canonical Uniswap v4 `PoolManager` `0x8366a39CC670B4001A1121B8F6A443A643e40951`):
  - `SessionAwarePricingHook`: `0x74F38d293ceA8f5C41Ef0157BD2Fb974a0ff95c0`
  - `SectorCorrelationRegistry`: `0xFafF1E212Ff537cfdBA50b39C204e48000d0aBEd`
  - `SessionOracleAdapter`: `0x9E32b8c63fE4f54F506704243a851EF3a65917b1`
  - `TimelockedPolicyRegistry`: `0xF28680Cd17Bd20b7eF50977E1e1e7313021ADbd1`
  - `SessionLendingOracle`: `0x01f099358fE1CBe1453e37d2c13b33ADca3A3322`
  - Live Off-Hours `tNBIS / tUSDG` Peer-Correlation Swap Tx: `0xa73449e46171998a7d64e2eb482c9dc6ba091a565bcbe7b3871309f2e27e9bee`
- **Target Deployment**: Robinhood Chain (`46630` / Mainnet), Arbitrum Orbit RWA venues, Unichain (`1301` / `130`), and Morpho / Aave RWA collateral markets.

## Core Security Scope (`contracts/src/`)

1. `ContinuousCurveMath.sol` & `SessionPriceMath.sol` — Full-`uint256` signed WAD `lnWad`, `expWad`, `softplusWad`, `sigmoidWad`, `tanhSqWad`, spot-invariant active virtual TVL (`2 * L * sqrt(P_close)`), and multi-tick `TickBitmap` + `SwapMath` post-swap simulation.
2. `SectorCorrelationRegistry.sol` — 8-asset packed cross-block EMA (`dt == 0` flash-loan immunity, instant withdrawal depth ratchet), US-exchange 30-day ADV $\times$ spot-invariant TVL shrinkage, ADV-weighted `2x2` Woodbury-Kalman conditional return solver, and 96h timelocked basket updates.
3. `SessionAwarePricingHook.sol` — Zero-custody Uniswap v4 `beforeSwap` 2-pass dynamic LP fee override, `afterAddLiquidity` / `afterRemoveLiquidity` / `afterSwap` EMA checkpoint synchronization, LVR Dutch-auction `REOPEN_DECAY`, and optional 64-byte ERC-7751 wallet max-fee guardrail.
4. `SessionOracleAdapter.sol` & `NYSECalendar.sol` — Multi-year US Eastern DST + holiday bitmaps, midnight/half-day `AggregatorV3` regular-close latching, `09:30 ET` reopen print gate, and one-way high-depth cross-chain witness.
5. `SessionLendingOracle.sol` — Self-pump-immune (`excludeSelf`) peer-isolated RWA collateral valuation, `REOPEN_AWAITING_FEED` stale-borrow freeze, and `min(peerFair, regularClose)` 95%-capped liquidation grace guard.
6. `TimelockedPolicyRegistry.sol` — 96h governance timelock, complete 13-condition regular-open relaxation gate, immutable post-init wiring, and one-way guardian safety ratchet.
