# Uniswap v4 Session-Aware Pricing & Contingent Escrow Standard (`#26297` — Audited V2.1)

Reference implementation, empirical equity weekend/holiday gap calibrator, ERC-7751 wallet decoder SDK, and governance RFC/Grant specifications for **Session-Aware Tokenized Equity Pricing on Uniswap v4** ([Uniswap Governance Forum #26297](https://gov.uniswap.org/t/discussion-should-v4-hooks-on-robinhood-chain-standardize-session-aware-pricing/26297)).

## Why V2.1 Exists (Beyond Brute-Force Hard Price Collars)

Tokenized equities trade `24/7` on-chain (e.g., Robinhood Chain `4663` / Testnet `46630`), while reference exchanges (NYSE/Nasdaq) close for **`65.5 hours`** every standard weekend (Friday `16:00 ET` $\rightarrow$ Monday `09:30 ET`), **`89.5 hours`** on 3-day holiday weekends, and **`41.5 hours`** on mid-week federal holidays.
- **Router wrappers (`GuardedSwapRouter`)** can be bypassed by calling `PoolManager` or `UniversalRouter` directly.
- **Brute-force hard price caps** halt trading completely whenever real weekend news shifts fair value beyond a static band.

Our **V2.1 Native Uniswap v4 Hook Standard** preserves continuous `24/7` price discovery while neutralizing off-hours pump-and-dump extraction (such as the `$28.84 -> $132.64` BONER/HIMS weekend squeeze):
1. **Bidirectional Elastic Surge Fees (`±safeBand`) + Upward Retail Soft Guardrail (`+safeBand`)**: Post-impact deviation + pool-isolated virtual stock inventory (`L / sqrtP`) dynamic LP fees (`beforeSwap`), paired with EIP-1153 transient-storage oversell-split protection.
2. **Dual-Bound Zero-Insolvency 16-Bracket Seller Escrow (`afterSwapReturnDelta`)**: Escrows `75%–80%` of net post-fee off-hours seller windfalls above `safeCeiling` until Monday's latched `09:30 ET` NYSE print (`O(16)` constant-gas settlement). Verified moves unlock `100%` to sellers; falsified bubbles donate `65%+` back to v4 LPs (`poolManager.donate()`, protected against same-block JIT LP sniping) and allocate `35%` to locked-share victim buyers under regressive price-tiered caps (`50%` down to `15%`).
3. **One-Way High-Depth Cross-Chain Witness (`SessionOracleAdapter`)**: Ignores external pumps when local pools are calm; raises the freeze floor during local rallies *only* when deep external venues (`TVL >= $5M`) confirm a genuine global move.
4. **Dual-Ticker Lending Isolation (`SessionLendingOracle`)**: Prevents *"pump spot without selling, borrow cash against inflated collateral"* attacks while capping off-hours grace (`<= 3%`, `<= 95%` LTV) so severe `24/7` crypto collateral crashes remain liquidatable.
5. **96-Hour Timelocked Governance (`TimelockedPolicyRegistry`)**: Enforces `>= 96h` (4-day) delay + Regular-Open execution gate on risk relaxation, plus a transparent one-way emergency tightening ratchet (`isEmergencyOverride`).

---

## Repository Structure

- `contracts/` — Foundry Solidity suite built on `Uniswap/v4-core` (`Solc 0.8.26`, `cancun` EVM):
  - `src/SessionAwarePricingHook.sol` — Native Uniswap v4 Hook (`afterInitialize`, `beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap`, `afterSwap`, `afterSwapReturnDelta`)
  - `src/EscrowSettlementVault.sol` — Dual-bound 16-bracket escrow, locked-share buyer relief & anti-JIT `PoolManager.donate()` vault
  - `src/oracle/SessionOracleAdapter.sol` & `src/libraries/NYSECalendar.sol` — Multi-year US Eastern DST + holiday bitmaps, persistent `09:30 ET` reopen print latching & one-way cross-chain witness
  - `src/lending/SessionLendingOracle.sol` — Bubble-isolated lending valuation & 95%-capped two-leg liquidation guard
  - `src/TimelockedPolicyRegistry.sol` — 96h timelock, regular-open relaxation gate & one-way guardian ratchet
  - `script/DeployRobinhoodTestnet.s.sol` — CREATE2 hook flag miner, role-separated setup & Robinhood Chain Testnet (`46630`) deployer
- `calibration/` — Empirical U.S. equity weekend/holiday close-to-reopen gap calibration engine (`12` tickers $\times$ `167` closures = `2,004` observations)
- `sdk/` — Zero-dependency TypeScript/ESM ERC-7751 `WrappedError` decoder, 96-byte `SwapHookData` encoder, and 16-bracket preview SDK
- `docs/` — Ready-to-publish Uniswap Governance `#26297` reply & `[RFC]`, Uniswap Foundation Grant + UFSF + DAO RFP proposal, and Business Playbook

---

## Quick Verification

```bash
# 1. Smart Contract Adversarial, Solvency & Multi-Decimal Tests (9/9 tests)
cd contracts && forge test -vv

# 2. 12-Equity Historical Weekend & Holiday Gap Calibration (2,004 closures)
cd .. && python3 calibration/gap_calibrator.py --verify

# 3. Wallet ERC-7751 Error Unwrapper & Preview SDK Build + Tests (3/3 tests)
cd sdk && npm test
```
