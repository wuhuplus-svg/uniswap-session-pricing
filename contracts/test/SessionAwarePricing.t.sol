// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolManager} from "v4-core/PoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {CustomRevert} from "v4-core/libraries/CustomRevert.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";

import {ISessionTypes} from "../src/interfaces/ISessionTypes.sol";
import {NYSECalendar} from "../src/libraries/NYSECalendar.sol";
import {SessionPriceMath} from "../src/libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../src/oracle/SessionOracleAdapter.sol";
import {EscrowSettlementVault} from "../src/EscrowSettlementVault.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

contract SessionAwarePricingTest is Test, ISessionTypes {
    using PoolIdLibrary for PoolKey;

    uint256 constant TUE_REGULAR_OCT6_UTC = 1_791_297_000;  // Tue Oct 6, 2026 10:30 EDT (14:30 UTC)
    uint256 constant SAT_CLOSED_OCT10_UTC = 1_791_655_200;  // Sat Oct 10, 2026 14:00 EDT (18:00 UTC)
    uint256 constant MON_REOPEN_OCT12_UTC = 1_791_811_805;  // Mon Oct 12, 2026 09:30:05 EDT (13:30:05 UTC)

    PoolManager manager;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest lpRouter;

    TimelockedPolicyRegistry registry;
    SessionOracleAdapter oracleAdapter;
    EscrowSettlementVault escrowVault;
    SessionAwarePricingHook hook;
    SessionLendingOracle lendingOracle;

    MockERC20 stockToken;
    MockERC20 quoteToken;

    PoolKey poolKey;
    PoolId poolId;

    address admin = address(this);
    address guardian = address(0xBEEF);
    address feeder = address(0xFEED);
    address lpProvider = address(0xA11CE);
    address retailBuyer1 = address(0xB0B1);
    address midTierBuyer = address(0xB0B2);
    address fomoBuyerHigh = address(0xB0B3);
    address moderateSeller1 = address(0x5E11);
    address whaleSeller2 = address(0x5E22);
    address manipulator = address(0xDEAD);

    function setUp() public {
        vm.warp(TUE_REGULAR_OCT6_UTC);

        manager = new PoolManager(admin);
        swapRouter = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);

        MockERC20 tokenA = new MockERC20("TokenA", "TKNA", 18);
        MockERC20 tokenB = new MockERC20("TokenB", "TKNB", 18);

        if (address(tokenA) < address(tokenB)) {
            stockToken = tokenA;
            quoteToken = tokenB;
        } else {
            stockToken = tokenB;
            quoteToken = tokenA;
        }

        registry = new TimelockedPolicyRegistry(admin, guardian, 96 hours);
        oracleAdapter = new SessionOracleAdapter(admin, feeder);
        escrowVault = new EscrowSettlementVault(manager, admin);
        lendingOracle = new SessionLendingOracle(registry, oracleAdapter);

        registry.setOracleAdapter(oracleAdapter);

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        address hookAddr = address(flags | (uint160(0x7777) << 16));

        deployCodeTo(
            "SessionAwarePricingHook.sol:SessionAwarePricingHook",
            abi.encode(manager, registry, oracleAdapter, escrowVault, true),
            hookAddr
        );
        hook = SessionAwarePricingHook(hookAddr);
        escrowVault.setAuthorizedHook(address(hook));
        oracleAdapter.setAuthorizedHook(address(hook));

        poolKey = PoolKey({
            currency0: Currency.wrap(address(stockToken)),
            currency1: Currency.wrap(address(quoteToken)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();

        SessionPolicy memory policy = SessionPolicy({
            enabled: true,
            isStockCurrency0: true,
            stockDecimals: 18,
            quoteDecimals: 18,
            safeBandBps: 500, // +5%
            extendedBandBps: 300, // +3%
            sellerEscrowRatioBps: 8000, // 80% escrowed
            normalFeePips: 3000, // 0.30%
            maxSurgeFeePips: 150_000, // 15.00%
            reopenMaxFeePips: 25_000, // 2.50%
            reopenDecaySeconds: 600, // 10 minutes
            maxOracleHeartbeat: 300, // 5 minutes
            minWitnessLiquidityUsd: 5_000_000e18,
            initialStockReserve: 45_000e18
        });
        registry.initializePolicy(poolId, policy);

        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        uint160 initSqrtPriceX96 = 433950517987477957849792512000; // sqrt(30) * 2^96
        manager.initialize(poolKey, initSqrtPriceX96);

        _fundAndApprove(lpProvider, 500_000e18, 20_000_000e18);
        _fundAndApprove(retailBuyer1, 100_000e18, 5_000_000e18);
        _fundAndApprove(midTierBuyer, 100_000e18, 5_000_000e18);
        _fundAndApprove(fomoBuyerHigh, 100_000e18, 5_000_000e18);
        _fundAndApprove(moderateSeller1, 100_000e18, 1_000_000e18);
        _fundAndApprove(whaleSeller2, 100_000e18, 1_000_000e18);
        _fundAndApprove(manipulator, 200_000e18, 10_000_000e18);

        vm.prank(lpProvider);
        lpRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: 250_000e18,
                salt: bytes32(0)
            }),
            ""
        );

        // Advance 1 block past initial LP add so anti-JIT guard sees settled historical liquidity
        vm.roll(block.number + 1);
    }

    // -------------------------------------------------------------------------
    // 1. Regular Session & Arbitrary 3rd-Party Router hookData Compatibility (XL-I01)
    // -------------------------------------------------------------------------
    function test_RegularSession_AndCustomAggregatorHookDataSafe() public {
        vm.warp(TUE_REGULAR_OCT6_UTC + 700);
        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        (SessionSnapshot memory snap,,, uint24 feePips,) = hook.previewSessionState(poolKey);
        assertEq(uint8(snap.state), uint8(SessionState.REGULAR_OPEN));
        assertEq(feePips, 3000);

        // Arbitrary 70-byte or 96-byte non-conforming aggregator payload never reverts normal swaps
        bytes memory thirdPartyPayload = abi.encode(uint256(0xDEADBEEF1234567890), uint256(99), uint256(42));
        vm.warp(SAT_CLOSED_OCT10_UTC);
        _swapBuyStockWithQuote(retailBuyer1, 10_000e18, thirdPartyPayload);
    }

    // -------------------------------------------------------------------------
    // 2. Weekend ERC-7751 Soft Guardrail & Post-Impact Surge Fee on Single Large Sweep (SC-M04)
    // -------------------------------------------------------------------------
    function test_WeekendSoftGuardrail_ERC7751Revert_AndPostImpactSurgeFee() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        (bool ok, bytes memory revData) = address(swapRouter).call(
            abi.encodeCall(
                PoolSwapTest.swap,
                (
                    poolKey,
                    SwapParams({
                        zeroForOne: false,
                        amountSpecified: -1_500_000e18,
                        sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    ""
                )
            )
        );
        assertFalse(ok);
        bytes4 topSelector;
        assembly {
            topSelector := mload(add(revData, 32))
        }
        assertEq(topSelector, CustomRevert.WrappedError.selector);

        // Opt-in single large sweep from $30 -> $110+ pays full post-impact surge fee (~15%), NOT 0.30%!
        bytes memory optIn = _hookData(manipulator, true, false);
        BalanceDelta d = _swapBuyStockWithQuote(manipulator, 1_500_000e18, optIn);
        uint256 stockOut = uint256(uint128(d.amount0()));
        // Without post-impact surge fee (0.30% fee), 1.5M quote buys > 26,000 shares; with 15% surge fee, < 24,000 shares
        assertLt(stockOut, 24_200e18, "Single large sweep charged post-impact surge LP fee");
    }

    // -------------------------------------------------------------------------
    // 3. Differentiated 3-Tier Settlement + 100% Full-Claim Solvency Proof (SC-C01, SC-C02, SC-I02)
    // -------------------------------------------------------------------------
    function test_DifferentiatedTiers_LockedBuyerRelief_And100PctClaimSolvency() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        // Stage 1: Move spot to ~$41
        _swapBuyStockWithQuote(manipulator, 240_000e18, _hookData(manipulator, true, false));

        // Buyer 1 locks purchased shares at ~$43 (< $55 Monday open!) -> receiptId = 1
        uint256 b1StockBefore = stockToken.balanceOf(retailBuyer1);
        _swapBuyStockWithQuote(retailBuyer1, 15_000e18, _hookData(retailBuyer1, true, true));
        assertEq(stockToken.balanceOf(retailBuyer1), b1StockBefore, "Protected shares locked in vault during swap");

        // Seller 1 sells 300 shares at ~$40 (< $55 Monday open!) -> sellerReceiptId = 1
        _swapSellStock(moderateSeller1, 300e18, _hookData(moderateSeller1, true, false));

        // Stage 2: Move spot to ~$64 -> Mid-tier buyer locks shares around ~$70 -> buyerReceiptId = 2
        _swapBuyStockWithQuote(manipulator, 420_000e18, _hookData(manipulator, true, false));
        _swapBuyStockWithQuote(midTierBuyer, 35_000e18, _hookData(midTierBuyer, true, true));

        // Stage 3: Pump to ~$118 -> FOMO high buyer locks shares (~$135) -> buyerReceiptId = 3; Whale dumps 1,500 shares -> sellerReceiptId = 2
        _swapBuyStockWithQuote(manipulator, 1_050_000e18, _hookData(manipulator, true, false));
        _swapBuyStockWithQuote(fomoBuyerHigh, 60_000e18, _hookData(fomoBuyerHigh, true, true));
        _swapSellStock(whaleSeller2, 1_500e18, _hookData(whaleSeller2, true, false));

        // Monday 09:30:05 EDT reopen print lands at $55.00
        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 55e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        hook.settleCompletedOffHoursEpoch(poolKey, 1);

        // Claim ALL seller receipts and ALL buyer receipts (100% exhaustion solvency check!)
        (uint256 s1Unlocked, uint256 s1Slashed) = escrowVault.claimSellerReceipt(1);
        assertGt(s1Unlocked, 0);
        assertEq(s1Slashed, 0, "Seller1 (< $55 open) unlocked 100%");

        (uint256 s2Unlocked, uint256 s2Slashed) = escrowVault.claimSellerReceipt(2);
        assertGt(s2Unlocked, 0);
        assertGt(s2Slashed, s2Unlocked);

        (uint256 b1StockRet, uint256 b1Payout) = escrowVault.claimBuyerRelief(1);
        assertGt(b1StockRet, 0, "Buyer1 gets 100% locked stock back");
        assertEq(b1Payout, 0, "Buyer1 (< $55 open) receives 0 bubble payout");

        (uint256 b2StockRet, uint256 b2Payout) = escrowVault.claimBuyerRelief(2);
        (uint256 b3StockRet, uint256 b3Payout) = escrowVault.claimBuyerRelief(3);
        assertGt(b2StockRet, 0);
        assertGt(b3StockRet, 0);
        assertGt(b2Payout, 0);
        assertGt(b3Payout, b2Payout);

        // Arbitrage pool spot back to ~$55 fair value and advance 10 min for full anti-JIT reserve stream maturity!
        vm.warp(block.timestamp + 10 minutes);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 55e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );
        vm.prank(manipulator);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -30_000e18,
                sqrtPriceLimitX96: 587619300000000000000000000000
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        uint256 pendingBefore = escrowVault.pendingLpReserveRaw(poolId);
        assertGt(pendingBefore, 0);
        uint256 flushed = hook.flushPendingLpReserve(poolKey);
        assertEq(flushed, pendingBefore);
        assertEq(escrowVault.pendingLpReserveRaw(poolId), 0);
    }

    // -------------------------------------------------------------------------
    // 4. Audit Counterexamples C-01 (A, B, C): Straddling Boundary & Mid-Epoch Witness Decay Solvency
    // -------------------------------------------------------------------------
    function test_AuditRegression_C01_StraddlingAndWitnessShift_100PctSolvent() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        // Counterexample A: Single seller inside straddling bracket, zero protected buyers, Monday opens == execPrice!
        _swapBuyStockWithQuote(manipulator, 120_000e18, _hookData(manipulator, true, false)); // Spot ~$35.4
        _swapSellStock(moderateSeller1, 200e18, _hookData(moderateSeller1, true, false)); // sellerReceiptId = 1

        (,,,,,, uint256 s1ExecPx, uint256 s1Escrow,) = escrowVault.sellerReceipts(1);
        assertGt(s1Escrow, 0);

        // Counterexample B & C in same epoch: Cross-chain witness raises ref to $50, buyer locks at $54,
        // then witness expires after 20 minutes back to $30, and Seller 2 sells at ~$44!
        vm.prank(feeder);
        oracleAdapter.pushCrossChainWitness(poolId, 50e18, 15_000_000e18);
        _swapBuyStockWithQuote(manipulator, 450_000e18, _hookData(manipulator, true, false)); // Spot ~$56
        _swapBuyStockWithQuote(midTierBuyer, 20_000e18, _hookData(midTierBuyer, true, true)); // buyerReceiptId = 1

        // 20 minutes later witness expires -> ceiling drops back from $52.50 to $31.50!
        vm.warp(SAT_CLOSED_OCT10_UTC + 20 minutes);
        _swapSellStock(whaleSeller2, 500e18, _hookData(whaleSeller2, true, false)); // sellerReceiptId = 2 (exec ~$49)

        // Monday reopens right at Seller 1's exact execPriceWad (straddling bracket boundary test!)
        vm.warp(MON_REOPEN_OCT12_UTC + 20 minutes);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, s1ExecPx, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        hook.settleCompletedOffHoursEpoch(poolKey, 1);

        // EVERY claimant withdraws without revert! Seller 1 gets 100.000% of `s1Escrow`!
        (uint256 u1, uint256 sl1) = escrowVault.claimSellerReceipt(1);
        assertEq(u1, s1Escrow, "Counterexample A: Seller1 receives 100% with zero insolvency");
        assertEq(sl1, 0);

        (uint256 u2,) = escrowVault.claimSellerReceipt(2);
        assertGt(u2, 0);
        (, uint256 bp1) = escrowVault.claimBuyerRelief(1);
        assertGt(bp1, 0);
    }

    // -------------------------------------------------------------------------
    // 5. Audit Regression C-02: Sybil Token Cycling Blocked & Early Buyer Voluntary Exit Works
    // -------------------------------------------------------------------------
    function test_AuditRegression_C02_EarlyUnlockForfeitsRelief_AndNoSybilCycling() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);
        _swapBuyStockWithQuote(manipulator, 400_000e18, _hookData(manipulator, true, false));

        // Buyer locks shares -> receiptId = 1, then decides on Sunday to withdraw shares early to sell
        uint256 balBefore = stockToken.balanceOf(retailBuyer1);
        _swapBuyStockWithQuote(retailBuyer1, 25_000e18, _hookData(retailBuyer1, true, true));
        assertEq(stockToken.balanceOf(retailBuyer1), balBefore);

        vm.prank(retailBuyer1);
        uint256 returnedEarly = escrowVault.withdrawBuyerSharesEarly(1);
        assertGt(returnedEarly, 0);
        assertEq(stockToken.balanceOf(retailBuyer1), balBefore + returnedEarly);

        // Even though retailBuyer1 holds plenty of shares on Monday, claiming receipt 1 reverts (already withdrawn)
        _swapSellStock(whaleSeller2, 400e18, _hookData(whaleSeller2, true, false));
        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );
        hook.settleCompletedOffHoursEpoch(poolKey, 1);

        vm.expectRevert(EscrowSettlementVault.AlreadyClaimed.selector);
        escrowVault.claimBuyerRelief(1);
    }

    // -------------------------------------------------------------------------
    // 6. Audit Regression H-01 (Oversell Split) & H-05 (Router Beneficiary Hijack Prevention)
    // -------------------------------------------------------------------------
    function test_AuditRegression_H01_OversellBlocked_AndH05_RouterBeneficiaryBlocked() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);
        _swapBuyStockWithQuote(manipulator, 600_000e18, _hookData(manipulator, true, false)); // Spot ~$65

        // H-05: Selling above safeCeiling with empty hookData (or beneficiary == swapRouter) MUST revert!
        vm.prank(moderateSeller1);
        vm.expectRevert(); // OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -200e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );

        vm.prank(moderateSeller1);
        vm.expectRevert(); // beneficiary == address(swapRouter) rejected!
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -200e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            _hookData(address(swapRouter), true, false)
        );

        // H-01: Single giant sell dumping from ~$65 all the way below $31.50 (say 30,000 shares -> ~$22) MUST revert!
        vm.prank(manipulator);
        vm.expectRevert(); // CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -30_000e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            _hookData(manipulator, true, false)
        );
    }

    // -------------------------------------------------------------------------
    // 7. Audit Regression H-02: Same-Block JIT LP Blocked & Persisted 09:30 Reopen Print Immune to Intraday Drop
    // -------------------------------------------------------------------------
    function test_AuditRegression_H02_SameBlockJitBlocked_AndIntradayDropImmune() public {
        // Same-block add + remove liquidity reverts with SAME_BLOCK_JIT_LIQUIDITY_BLOCKED
        vm.startPrank(lpProvider);
        lpRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1_000e18, salt: bytes32(uint256(1))}),
            ""
        );
        vm.expectRevert();
        lpRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -600,
                tickUpper: 600,
                liquidityDelta: -1_000e18,
                salt: bytes32(uint256(1))
            }),
            ""
        );
        vm.stopPrank();

        // Weekend trade at ~$48
        vm.roll(block.number + 1);
        vm.warp(SAT_CLOSED_OCT10_UTC);
        _swapBuyStockWithQuote(manipulator, 350_000e18, _hookData(manipulator, true, false));
        _swapSellStock(moderateSeller1, 200e18, _hookData(moderateSeller1, true, false)); // exec ~$45

        // Monday 09:30:05 EDT opens at $60.00!
        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 60e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        // Attacker waits until Monday 15:00 EDT after price crashes intraday to $25.00, hoping to slash Seller1!
        vm.warp(MON_REOPEN_OCT12_UTC + 5 hours);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 25e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );

        // Settlement STILL uses the latched 09:30 ET reopen print ($60.00), NOT the 15:00 ET $25.00 print!
        hook.settleCompletedOffHoursEpoch(poolKey, 1);
        (,,,, uint256 settledReopenPx,,,,) = escrowVault.getEpochSummary(poolId, 1);
        assertEq(settledReopenPx, 60e18, "Must settle against latched 09:30 ET open print");

        (uint256 unlocked, uint256 slashed) = escrowVault.claimSellerReceipt(1);
        assertGt(unlocked, 0);
        assertEq(slashed, 0, "Intraday afternoon drop cannot slash morning-verified seller");
    }

    // -------------------------------------------------------------------------
    // 8. Audit Regression H-03 & C-03: Inverse Ordering (`isStockCurrency0 == false`) + 6-Decimal USDC
    // -------------------------------------------------------------------------
    function test_AuditRegression_H03_InverseOrder_6DecUSDC_ExtremeHighPricePrecision() public {
        // Pure math verification across extreme low sqrtPriceX96 (< 2^48!) when currency0 = 6-dec USDC, currency1 = 18-dec Stock
        // Suppose 1 Stock = $50,000 USDC -> raw1 / raw0 = 1e18 / (50,000 * 1e6) = 2e7
        // Wait: if raw1/raw0 = 1e18 / 5e10 = 2e7, sqrtPriceX96 > 2^96; what if 1 Stock = $1e16 USDC (hyper-price)?
        // raw1 / raw0 = 1e18 / (1e16 * 1e6) = 1e-4 -> sqrtPriceX96 = 0.01 * 2^96;
        // What if sqrtPriceX96 = 2^40 (< 2^48, where v1 returned $0.00!)?
        uint160 tinySqrtX96 = uint160(1) << 40;
        uint256 highPxWad = SessionPriceMath.sqrtPriceX96ToPriceWad(tinySqrtX96, false, 18, 6);
        assertGt(highPxWad, 1e30, "isStockCurrency0=false at sqrtPriceX96 < 2^48 preserves full high price");

        // End-to-end live v4 pool test with 6-decimal USDC as currency0 and 18-decimal Stock as currency1!
        MockERC20 t0 = new MockERC20("T0", "T0", 6);
        MockERC20 t1 = new MockERC20("T1", "T1", 18);
        MockERC20 usdc6;
        MockERC20 stock18;
        if (address(t0) < address(t1)) {
            usdc6 = t0;
            stock18 = t1;
        } else {
            // Deploy additional 18-dec tokens until address > usdc6
            usdc6 = t0;
            while (address(t1) < address(usdc6)) {
                t1 = new MockERC20("T1", "T1", 18);
            }
            stock18 = t1;
        }

        PoolKey memory invKey = PoolKey({
            currency0: Currency.wrap(address(usdc6)),
            currency1: Currency.wrap(address(stock18)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        PoolId invId = invKey.toId();

        SessionPolicy memory invPol = SessionPolicy({
            enabled: true,
            isStockCurrency0: false,
            stockDecimals: 18,
            quoteDecimals: 6,
            safeBandBps: 500,
            extendedBandBps: 300,
            sellerEscrowRatioBps: 8000,
            normalFeePips: 3000,
            maxSurgeFeePips: 150_000,
            reopenMaxFeePips: 25_000,
            reopenDecaySeconds: 600,
            maxOracleHeartbeat: 300,
            minWitnessLiquidityUsd: 5_000_000e18,
            initialStockReserve: 10_000e18
        });
        registry.initializePolicy(invId, invPol);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(invId, 100e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);

        // At $100 USDC (6 dec) per 1 Stock (18 dec): raw1 / raw0 = 1e18 / 100e6 = 1e10 -> sqrt(1e10) = 1e5 -> 1e5 * 2^96
        uint160 invSqrtInit = uint160(100_000) * uint160(1 << 96);
        manager.initialize(invKey, invSqrtInit);

        (, uint256 checkSpot,,,) = hook.previewSessionState(invKey);
        assertApproxEqRel(checkSpot, 100e18, 0.001e18);

        usdc6.mint(lpProvider, 50_000_000e6);
        stock18.mint(lpProvider, 500_000e18);
        usdc6.mint(manipulator, 10_000_000e6);
        stock18.mint(whaleSeller2, 50_000e18);

        vm.startPrank(lpProvider);
        usdc6.approve(address(lpRouter), type(uint256).max);
        stock18.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(
            invKey,
            ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: 50_000e12, salt: 0}),
            ""
        );
        vm.stopPrank();

        vm.warp(SAT_CLOSED_OCT10_UTC);
        vm.roll(block.number + 1);

        // Buy Stock (`currency1`) with 6-dec USDC (`currency0` -> `zeroForOne = true`!), pushing spot from $100 -> ~$185
        vm.startPrank(manipulator);
        usdc6.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            invKey,
            SwapParams({zeroForOne: true, amountSpecified: -200_000e6, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            _hookData(manipulator, true, false)
        );
        vm.stopPrank();

        // Sell Stock (`currency1` -> `zeroForOne = false`) for 6-dec USDC above $105 ceiling -> escrows 6-dec USDC!
        vm.startPrank(whaleSeller2);
        stock18.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            invKey,
            SwapParams({zeroForOne: false, amountSpecified: -150e18, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            _hookData(whaleSeller2, true, false)
        );
        vm.stopPrank();

        (,,,,, uint256 esc6,,,) = escrowVault.getEpochSummary(invId, 1);
        assertGt(esc6, 1_000e6, "6-decimal USDC escrowed accurately in inverse pool");
    }

    // -------------------------------------------------------------------------
    // 9. Governance 96h Timelock + Open-Hours Gate + Lending 95% Cap + Year Rollover (XL-H03, SC-M01..M03)
    // -------------------------------------------------------------------------
    function test_Governance96h_OpenHoursGate_LendingBadDebtCap_AndNewYearRollover() public {
        // 1) 96h Timelock + Regular-Session Relaxation Gate
        SessionPolicy memory wider = registry.getPolicy(poolId);
        wider.safeBandBps = 2500; // 25% band

        registry.queuePolicyUpdate(poolId, wider);

        // Fails at +90 hours (< 96h 3-day holiday weekend protection)
        vm.warp(TUE_REGULAR_OCT6_UTC + 90 hours);
        vm.expectRevert();
        registry.executePolicyUpdate(poolId);

        // At +98 hours (Saturday Oct 10 afternoon = CLOSED!), 96h has elapsed, BUT relaxation is STILL blocked because market is CLOSED!
        vm.warp(TUE_REGULAR_OCT6_UTC + 98 hours);
        vm.expectRevert(TimelockedPolicyRegistry.RelaxationRequiresRegularOpenSession.selector);
        registry.executePolicyUpdate(poolId);

        // Succeeds cleanly once Monday Oct 12 09:30 ET regular session opens!
        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );
        registry.executePolicyUpdate(poolId);
        assertEq(registry.getPolicy(poolId).safeBandBps, 2500);

        // 2) Lending SC-M03: Even with safeBandBps = 2500 (25%) and 80% LTV, underwater position ($2,900 ETH vs $3,000 TSLA debt) IS liquidatable!
        vm.warp(MON_REOPEN_OCT12_UTC + 5 days); // Next Saturday
        (bool canLiqUnderwater, uint256 hfUnder) =
            lendingOracle.canLiquidatePosition(poolId, false, 100e18, 2_900e18, 8000);
        assertTrue(canLiqUnderwater, "Underwater position (<100% collateralization) is never blocked from liquidation");
        assertLt(hfUnder, 1e18);

        // And borderline noise position ($3,700 ETH * 80% = $2,960 vs $3,000 debt, within 3% off-hours grace) throws LENDING_EQUITY_LEG_FROZEN
        vm.expectRevert();
        lendingOracle.enforceLiquidationAllowed(poolId, false, 100e18, 3_700e18, 8000);

        // 3) SC-M01: Dec 31, 2026 17:00 EST -> nextRegularOpen skips Fri Jan 1, 2027 (New Year's Day) and lands on Mon Jan 4, 2027 09:30 EST!
        // Thu Dec 31, 2026 22:00 UTC (17:00 EST) = 1798754400
        NYSECalendar.YearBitmaps memory emptyBm;
        (NYSECalendar.CalendarWindow winNYE,, uint40 nextOpen2027) =
            NYSECalendar.classifyTimestamp(1_798_754_400, emptyBm, emptyBm);
        assertEq(uint8(winNYE), uint8(NYSECalendar.CalendarWindow.EXTENDED));
        // Mon Jan 4, 2027 09:30 EST = 14:30 UTC = 1799073000
        assertEq(nextOpen2027, 1_799_073_000, "Automatically skips Jan 1 New Year holiday into 2027");
    }

    // -------------------------------------------------------------------------
    // 10. Round-2 Regression Proofs: R2-H01, R2-H02, R2-M01, R2-M02
    // -------------------------------------------------------------------------
    function test_Round2Regressions_OnlyHookLatch_ConfiguredStale_NoWashDilution_SharedRouterLP() public {
        // R2-H01: External caller cannot call `getOrLatchVerifiedReopenPrint` with spoofed policy
        SessionPolicy memory fakePol = registry.getPolicy(poolId);
        fakePol.maxOracleHeartbeat = 0;
        vm.prank(manipulator);
        vm.expectRevert(SessionOracleAdapter.Unauthorized.selector);
        oracleAdapter.getOrLatchVerifiedReopenPrint(poolId, fakePol, uint40(MON_REOPEN_OCT12_UTC));

        // R2-M02: Two distinct LP positions sharing `lpRouter` in the SAME block do NOT block an older LP's withdrawal!
        vm.warp(TUE_REGULAR_OCT6_UTC + 20 minutes);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );
        // Manipulator adds a new LP position (salt=99) via shared `lpRouter`, while `lpProvider` withdraws old position (salt=0) in same block!
        vm.prank(manipulator);
        lpRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 100e18, salt: bytes32(uint256(99))}),
            ""
        );
        vm.prank(lpProvider);
        lpRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: -100e18, salt: bytes32(0)}),
            ""
        );

        // R2-M01: Wash-locker locking & immediately withdrawing early does NOT dilute honest buyer's Monday relief!
        vm.warp(SAT_CLOSED_OCT10_UTC);
        _swapBuyStockWithQuote(manipulator, 400_000e18, _hookData(manipulator, true, false)); // Spot ~$50
        _swapBuyStockWithQuote(retailBuyer1, 20_000e18, _hookData(retailBuyer1, true, true)); // receipt 1 (honest)

        // Manipulator wash-locks $300,000 and immediately withdraws early!
        _swapBuyStockWithQuote(manipulator, 300_000e18, _hookData(manipulator, true, true)); // receipt 2 (wash)
        vm.prank(manipulator);
        escrowVault.withdrawBuyerSharesEarly(2);

        // Whale seller provides plenty of slashed escrow
        _swapSellStock(whaleSeller2, 2_000e18, _hookData(whaleSeller2, true, false));

        // R2-H02: Configure 2026 calendar -> if Monday 09:30 ET passes by >45m with NO print, state MUST be ORACLE_STALE (NOT CLOSED!)
        oracleAdapter.setYearlyCalendarBitmaps(2026, 0, 0, 0, 0);
        vm.warp(MON_REOPEN_OCT12_UTC + 50 minutes);
        (SessionSnapshot memory staleSnap,,,,) = hook.previewSessionState(poolKey);
        assertEq(uint8(staleSnap.state), uint8(SessionState.ORACLE_STALE), "Configured trading day outage must be STALE");

        // Once live Monday print lands at $30.00, settle and verify honest buyer receives 100% of their regressive cap (zero dilution!)
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(
            poolId, 30e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR
        );
        hook.settleCompletedOffHoursEpoch(poolKey, 1);

        (, uint256 honestPayout) = escrowVault.claimBuyerRelief(1);
        assertGt(honestPayout, 2_000e18, "Honest buyer receives full undiluted regressive payout");
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------
    function _hookData(address beneficiary, bool confirmPremium, bool lockBuyer)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(
            SwapHookData({
                beneficiary: beneficiary,
                confirmOffHoursPremium: confirmPremium,
                lockForBuyerProtection: lockBuyer
            })
        );
    }

    function _fundAndApprove(address actor, uint256 stockAmt, uint256 quoteAmt) internal {
        stockToken.mint(actor, stockAmt);
        quoteToken.mint(actor, quoteAmt);
        vm.startPrank(actor);
        stockToken.approve(address(swapRouter), type(uint256).max);
        quoteToken.approve(address(swapRouter), type(uint256).max);
        stockToken.approve(address(lpRouter), type(uint256).max);
        quoteToken.approve(address(lpRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swapBuyStockWithQuote(address buyer, uint256 exactQuoteIn, bytes memory hookData)
        internal
        returns (BalanceDelta)
    {
        vm.prank(buyer);
        return swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -int256(exactQuoteIn),
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }

    function _swapSellStock(address seller, uint256 exactStockIn, bytes memory hookData)
        internal
        returns (BalanceDelta)
    {
        vm.prank(seller);
        return swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(exactStockIn),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }
}
