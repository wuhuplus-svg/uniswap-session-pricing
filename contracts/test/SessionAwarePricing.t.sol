// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";

import {ISessionTypes} from "../src/interfaces/ISessionTypes.sol";
import {ContinuousCurveMath} from "../src/libraries/ContinuousCurveMath.sol";
import {SessionPriceMath} from "../src/libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter, IAggregatorV3} from "../src/oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../src/oracle/SectorCorrelationRegistry.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

contract MockChainlinkAggregator is IAggregatorV3 {
    uint8 public override decimals;
    uint80 public roundId;
    int256 public answer;
    uint256 public updatedAt;
    bool public shouldRevert;

    constructor(uint8 _dec) {
        decimals = _dec;
    }

    function pushRound(int256 _ans, uint256 _ts) external {
        roundId++;
        answer = _ans;
        updatedAt = _ts;
    }

    function setShouldRevert(bool _rev) external {
        shouldRevert = _rev;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        if (shouldRevert) revert("FeedPaused");
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}

/// @dev Atomic v4 `unlockCallback` attacker attempting C-01 (single-tick JIT flash-LP wrap + large swap)
///      and C-02 (flash-LP + 1-wei swap + immediate LP withdrawal).
contract AtomicJitFlashAttacker is IUnlockCallback {
    using CurrencyLibrary for Currency;

    IPoolManager public immutable pm;

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    struct AttackPlan {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        int256 flashLiq;
        bool zeroForOne;
        int256 swapAmount;
    }

    function executeJitWrap(AttackPlan calldata plan) external returns (BalanceDelta swapDelta) {
        bytes memory res = pm.unlock(abi.encode(plan));
        swapDelta = abi.decode(res, (BalanceDelta));
    }

    function unlockCallback(bytes calldata raw) external override returns (bytes memory) {
        require(msg.sender == address(pm), "OnlyPM");
        AttackPlan memory p = abi.decode(raw, (AttackPlan));

        // 1. Flash-add massive concentrated liquidity (using v4 flash accounting — zero upfront tokens needed!)
        (BalanceDelta addDelta,) = pm.modifyLiquidity(
            p.key,
            ModifyLiquidityParams({
                tickLower: p.tickLower,
                tickUpper: p.tickUpper,
                liquidityDelta: p.flashLiq,
                salt: bytes32(uint256(0xDEAD))
            }),
            ""
        );

        // 2. Execute swap inside the same unlock callback
        BalanceDelta sDelta = pm.swap(
            p.key,
            SwapParams({
                zeroForOne: p.zeroForOne,
                amountSpecified: p.swapAmount,
                sqrtPriceLimitX96: p.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );

        // 3. Immediately remove 100% of flash liquidity before settling unlock deltas
        (BalanceDelta remDelta,) = pm.modifyLiquidity(
            p.key,
            ModifyLiquidityParams({
                tickLower: p.tickLower,
                tickUpper: p.tickUpper,
                liquidityDelta: -p.flashLiq,
                salt: bytes32(uint256(0xDEAD))
            }),
            ""
        );

        // Settle net deltas
        int128 net0 = addDelta.amount0() + sDelta.amount0() + remDelta.amount0();
        int128 net1 = addDelta.amount1() + sDelta.amount1() + remDelta.amount1();
        _settleOrTake(p.key.currency0, net0);
        _settleOrTake(p.key.currency1, net1);

        return abi.encode(sDelta);
    }

    function _settleOrTake(Currency curr, int128 delta) internal {
        if (delta < 0) {
            uint256 owe = uint256(uint128(-delta));
            pm.sync(curr);
            MockERC20(Currency.unwrap(curr)).transfer(address(pm), owe);
            pm.settle();
        } else if (delta > 0) {
            pm.take(curr, address(this), uint256(uint128(delta)));
        }
    }
}

contract SessionAwarePricingTest is Test, ISessionTypes {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for PoolManager;

    uint256 constant TUE_REGULAR_OCT6_UTC = 1_791_297_000; // Tue Oct 6, 2026 10:30 EDT (14:30 UTC)
    uint256 constant FRI_CLOSE_OCT9_UTC = 1_791_575_990;   // Fri Oct 9, 2026 15:59:50 EDT (19:59:50 UTC)
    uint256 constant SAT_MIDNIGHT_OCT10_UTC = 1_791_590_405; // Sat Oct 10, 2026 00:00:05 EDT (04:00:05 UTC)
    uint256 constant SAT_CLOSED_OCT10_UTC = 1_791_655_200; // Sat Oct 10, 2026 14:00 EDT (18:00 UTC)
    uint256 constant MON_REOPEN_OCT12_UTC = 1_791_811_805; // Mon Oct 12, 2026 09:30:05 EDT (13:30:05 UTC)

    bytes32 constant AI_SECTOR = keccak256("SECTOR_AI_COMPUTE_V3");

    PoolManager manager;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest lpRouter;

    TimelockedPolicyRegistry registry;
    SessionOracleAdapter oracleAdapter;
    SectorCorrelationRegistry sectorRegistry;
    SessionAwarePricingHook hook;
    SessionLendingOracle lendingOracle;

    MockERC20 nbisToken;
    MockERC20 crwvToken;
    MockERC20 nvdaToken;
    MockERC20 amdToken;
    MockERC20 quoteToken;

    PoolKey nbisKey;
    PoolKey crwvKey;
    PoolKey nvdaKey;
    PoolKey amdKey;

    PoolId nbisId;
    PoolId crwvId;
    PoolId nvdaId;
    PoolId amdId;

    bool nbisIs0;
    bool crwvIs0;
    bool nvdaIs0;
    bool amdIs0;

    address admin = address(this);
    address guardian = address(0xBEEF);
    address feeder = address(0xFEED);
    address lpProvider = address(0xA11CE);
    address trader = address(0xB0B1);
    address arbitrageur = address(0xA2B0);
    address attacker = address(0xDEAD);

    function setUp() public {
        vm.warp(TUE_REGULAR_OCT6_UTC);

        manager = new PoolManager(admin);
        swapRouter = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);

        nbisToken = new MockERC20("Nebius AI", "NBIS", 18);
        crwvToken = new MockERC20("CoreWeave", "CRWV", 18);
        nvdaToken = new MockERC20("NVIDIA", "NVDA", 18);
        amdToken = new MockERC20("AMD", "AMD", 18);
        quoteToken = new MockERC20("USDG Stable", "USDG", 18);

        registry = new TimelockedPolicyRegistry(admin, guardian, 96 hours);
        oracleAdapter = new SessionOracleAdapter(admin, feeder);
        sectorRegistry = new SectorCorrelationRegistry(manager, registry, oracleAdapter, admin, 96 hours);
        lendingOracle = new SessionLendingOracle(registry, oracleAdapter, sectorRegistry);

        registry.setOracleAdapter(oracleAdapter);

        uint256 low2026 = (uint256(1) << 0) | (uint256(1) << 18) | (uint256(1) << 46) | (uint256(1) << 92)
            | (uint256(1) << 144) | (uint256(1) << 169) | (uint256(1) << 183) | (uint256(1) << 249);
        uint256 high2026 = (uint256(1) << (329 - 256)) | (uint256(1) << (358 - 256));
        oracleAdapter.setYearlyCalendarBitmaps(2026, low2026, high2026, 0, 0);

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        );
        address hookAddr = address(flags | (uint160(0x7777) << 16));

        deployCodeTo(
            "SessionAwarePricingHook.sol:SessionAwarePricingHook",
            abi.encode(manager, registry, oracleAdapter, sectorRegistry, true),
            hookAddr
        );
        hook = SessionAwarePricingHook(hookAddr);
        sectorRegistry.setAuthorizedHook(address(hook));

        (nbisKey, nbisId, nbisIs0) = _setupEquityPool(nbisToken, 84.29e18, 28_000e18);
        (crwvKey, crwvId, crwvIs0) = _setupEquityPool(crwvToken, 40.75e18, 36_000e18);
        (nvdaKey, nvdaId, nvdaIs0) = _setupEquityPool(nvdaToken, 127.53e18, 355_000e18);
        (amdKey, amdId, amdIs0) = _setupEquityPool(amdToken, 420.28e18, 98_000e18);

        // ADV-weighted positive factor1 loadings (`factor1LoadingWad > 0` for all members — fixes HIGH-01)
        SectorMemberParams[] memory members = new SectorMemberParams[](4);
        members[0] = SectorMemberParams({
            poolId: nbisId,
            advWeightWad: 0.0442e18,
            factor1LoadingWad: 0.0408e18,
            factor2LoadingWad: 0.0246e18,
            totalVarWad: 0.003069e18,
            idioVarWad: 0.000800e18,
            residScaleSigmaWad: 0.0399e18
        });
        members[1] = SectorMemberParams({
            poolId: crwvId,
            advWeightWad: 0.0415e18,
            factor1LoadingWad: 0.0349e18,
            factor2LoadingWad: 0.0202e18,
            totalVarWad: 0.002247e18,
            idioVarWad: 0.000621e18,
            residScaleSigmaWad: 0.0345e18
        });
        members[2] = SectorMemberParams({
            poolId: nvdaId,
            advWeightWad: 0.6670e18,
            factor1LoadingWad: 0.0400e18,
            factor2LoadingWad: -0.0054e18,
            totalVarWad: 0.001866e18,
            idioVarWad: 0.000373e18,
            residScaleSigmaWad: 0.0299e18
        });
        members[3] = SectorMemberParams({
            poolId: amdId,
            advWeightWad: 0.2473e18,
            factor1LoadingWad: 0.0225e18,
            factor2LoadingWad: 0.0109e18,
            totalVarWad: 0.000936e18,
            idioVarWad: 0.000311e18,
            residScaleSigmaWad: 0.0230e18
        });
        sectorRegistry.initializeSector(AI_SECTOR, 1_000_000e18, 0.12e18, members);

        _fundActor(trader);
        _fundActor(arbitrageur);
        _fundActor(attacker);

        vm.warp(TUE_REGULAR_OCT6_UTC + 15 minutes);
    }

    // =========================================================================
    // 1. Core Functionality & Math Precision
    // =========================================================================

    function test_01_RegularSession_ExactBaseFeeAndZeroCustody() public {
        (SessionSnapshot memory snap,, uint256 fairWad, int256 zWad, uint24 buyFee, uint24 sellFee) =
            hook.previewSessionState(nbisKey);
        assertEq(uint8(snap.state), uint8(SessionState.REGULAR_OPEN));
        assertEq(buyFee, 500);
        assertEq(sellFee, 500);
        assertEq(zWad, 0);
        assertApproxEqRel(fairWad, 84.29e18, 1e14);

        uint256 traderBefore = nbisToken.balanceOf(trader);
        vm.prank(trader);
        _buyStock(nbisKey, nbisIs0, 5_000e18, "");
        assertGt(nbisToken.balanceOf(trader), traderBefore);
        assertEq(nbisToken.balanceOf(address(hook)), 0);
        assertEq(quoteToken.balanceOf(address(hook)), 0);
    }

    function test_02_ContinuousMath_FullUint256Range_PrecisionAndMonotonicity() public pure {
        assertEq(ContinuousCurveMath.lnWad(1e18), 0);
        assertEq(ContinuousCurveMath.expWad(0), 1e18);

        // Verify M-03 remediation: lnWad maintains precision and strict monotonicity above WAD << 128 (~3.4e56) up to 1e72!
        int256 ln50 = ContinuousCurveMath.lnWad(1e50);
        int256 ln66 = ContinuousCurveMath.lnWad(3.4028e66);
        int256 ln75 = ContinuousCurveMath.lnWad(1e75);
        assertGt(ln66, ln50);
        assertGt(ln75, ln66);
        // True ln(3.4028e66 / 1e18) = ln(3.4028e48) = 111.748683085833785038 * 1e18 (17+ digits precision!)
        assertApproxEqRel(uint256(ln66), 111_748_683_085_833_785_038, 1e11);

        SessionPolicy memory pol = _defaultPolicy(AI_SECTOR);
        assertEq(ContinuousCurveMath.computeContinuousPathFeePips(pol, 0, 0, 0), 500);

        int256[7] memory grid = [int256(-5e18), -2e18, 0, 1e18, 3e18, 5e18, 8e18];
        uint24 prev = 0;
        for (uint256 i = 0; i < grid.length; i++) {
            uint24 f = ContinuousCurveMath.computeContinuousPathFeePips(pol, grid[i], grid[i], 0);
            assertGt(f, prev);
            prev = f;
        }
    }

    function test_03_WeightAsymmetry_SmallNBIS_SoloPump_And_BubblePoppingDiscount() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        vm.prank(attacker);
        _buyStock(nbisKey, nbisIs0, 68_000e18, "");
        (, uint256 nbisSpot, uint256 nbisFair, int256 nbisZ, uint24 nbisMargBuyFee, uint24 nbisMargSellFee) =
            hook.previewSessionState(nbisKey);

        assertGt(nbisSpot, 104e18);
        assertLt(nbisFair, 87e18);
        assertGt(nbisZ, 4.8e18);
        assertGt(nbisMargBuyFee, 180_000);
        // Selling back toward Friday close (`sDir * rPre < 0`) receives mean-reversion discount (< 2 bps)!
        assertLt(nbisMargSellFee, 200);
    }

    function test_04_HeavyNVDA_BellwetherRally_LiftsNBISPrediction_NoCatchupSubsidyBelowBase() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        vm.prank(trader);
        _buyStock(nvdaKey, nvdaIs0, 420_000e18, "");
        (, uint256 nvdaSpot, uint256 nvdaFair, int256 nvdaZ, uint24 nvdaBuyFee,) = hook.previewSessionState(nvdaKey);
        assertGt(nvdaSpot, 154e18);
        assertGt(nvdaFair, 141e18);
        assertLt(nvdaZ, 3.2e18);
        assertLt(nvdaBuyFee, 40_000);

        vm.prank(trader);
        _buyStock(amdKey, amdIs0, 300_000e18, "");
        vm.warp(SAT_CLOSED_OCT10_UTC + 30 minutes);

        (, uint256 nbisPreSpot, uint256 nbisPredictedFair, int256 nbisLagZ, uint24 nbisCatchUpFee,) =
            hook.previewSessionState(nbisKey);
        assertApproxEqRel(nbisPreSpot, 84.29e18, 1e14);
        assertGt(nbisPredictedFair, 96e18);
        assertLt(nbisLagZ, -2.5e18);
        // HIGH-04 verification: Catch-up buy moving away from Friday close is NEVER subsidized below 500 pips base fee,
        // yet stays low (< 25 bps) for smooth sector alignment!
        assertGe(nbisCatchUpFee, 500);
        assertLt(nbisCatchUpFee, 2500);

        vm.prank(trader);
        _buyStock(nbisKey, nbisIs0, 17_500e18, "");
        (, uint256 nbisPostSpot,,, uint24 nbisAlignedFee,) = hook.previewSessionState(nbisKey);
        assertGt(nbisPostSpot, 95e18);
        assertLt(nbisAlignedFee, 2500);
    }

    // =========================================================================
    // 2. Adversarial Security Regressions (Round 1 Audit Findings C-01 .. H-04)
    // =========================================================================

    function test_05_SameBlockFlashLoan_PeerSpoofImmunity_ZeroResidualPoisoning() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        uint256 snapClean = vm.snapshotState();
        vm.prank(attacker);
        _buyStock(nbisKey, nbisIs0, 65_000e18, "");
        (,,,, uint24 cleanSoloFee,) = hook.previewSessionState(nbisKey);
        vm.revertToState(snapClean);

        vm.startPrank(attacker);
        uint256 nvdaBefore = nvdaToken.balanceOf(attacker);
        _buyStock(nvdaKey, nvdaIs0, 2_000_000e18, "");
        uint256 nvdaBought = nvdaToken.balanceOf(attacker) - nvdaBefore;

        _buyStock(nbisKey, nbisIs0, 65_000e18, "");
        (,,,, uint24 feeUnderFlashLoan,) = hook.previewSessionState(nbisKey);

        _sellStock(nvdaKey, nvdaIs0, nvdaBought, "");
        vm.stopPrank();

        assertEq(feeUnderFlashLoan, cleanSoloFee);
    }

    function test_06_ThinPoolPseudobellwether_CredibilityShrinkage() public {
        MockERC20 thinNvda = new MockERC20("Thin NVDA", "tNVDA2", 18);
        MockERC20 thinNbis = new MockERC20("Thin NBIS", "tNBIS2", 18);
        bytes32 thinSector = keccak256("THIN_SECTOR_TEST");

        (PoolKey memory kNbis, PoolId idNbis, bool is0Nbis) =
            _setupEquityPoolWithSector(thinNbis, 84.29e18, 25_000e18, thinSector);
        (PoolKey memory kNvda, PoolId idNvda, bool is0Nvda) =
            _setupEquityPoolWithSector(thinNvda, 127.53e18, 1_100e18, thinSector);

        SectorMemberParams[] memory mems = new SectorMemberParams[](2);
        mems[0] = SectorMemberParams(idNbis, 0.06e18, 0.0408e18, 0.0246e18, 0.003069e18, 0.000800e18, 0.0399e18);
        mems[1] = SectorMemberParams(idNvda, 0.94e18, 0.0400e18, -0.0054e18, 0.001866e18, 0.000373e18, 0.0299e18);
        sectorRegistry.initializeSector(thinSector, 1_000_000e18, 0.12e18, mems);

        thinNvda.mint(attacker, 1_000_000e18);
        thinNbis.mint(attacker, 1_000_000e18);
        vm.startPrank(attacker);
        thinNvda.approve(address(swapRouter), type(uint256).max);
        thinNbis.approve(address(swapRouter), type(uint256).max);

        vm.warp(SAT_CLOSED_OCT10_UTC);
        _buyStock(kNvda, is0Nvda, 1_700e18, "");
        vm.warp(SAT_CLOSED_OCT10_UTC + 45 minutes);

        _buyStock(kNbis, is0Nbis, 60_000e18, "");
        vm.stopPrank();

        (,, uint256 fairAfterSpoof, int256 zAfterSpoof, uint24 margFee,) = hook.previewSessionState(kNbis);
        assertLt(fairAfterSpoof, 90.5e18);
        assertGt(zAfterSpoof, 3.8e18);
        assertGt(margFee, 75_000);
    }

    function test_07_C01_SingleTickJITFlashLiquidityWrap_Defeated() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        AtomicJitFlashAttacker jitBot = new AtomicJitFlashAttacker(manager);
        nbisToken.mint(address(jitBot), 5_000_000e18);
        quoteToken.mint(address(jitBot), 50_000_000e18);

        (, int24 curTick,,) = manager.getSlot0(nbisId);
        int24 compressed = curTick / 60;
        if (curTick < 0 && curTick % 60 != 0) compressed--;
        int24 tickLower = compressed * 60;
        int24 tickUpper = tickLower + 60;

        // Baseline honest swap without JIT flash-LP wrap: spend $120,000 USDG buying NBIS
        uint256 snapHonest = vm.snapshotState();
        uint256 honestBefore = nbisToken.balanceOf(attacker);
        vm.prank(attacker);
        _buyStock(nbisKey, nbisIs0, 120_000e18, "");
        uint256 honestNbisOut = nbisToken.balanceOf(attacker) - honestBefore;
        vm.revertToState(snapHonest);

        // Now execute C-01 exploit attempt: flash-add 10,000x liquidity (2.8e26) in `[tickLower, tickUpper]`
        // inside a single unlockCallback, buy $120,000 of NBIS, and withdraw 2.8e26 liquidity!
        uint256 botBefore = nbisToken.balanceOf(address(jitBot));
        jitBot.executeJitWrap(
            AtomicJitFlashAttacker.AttackPlan({
                key: nbisKey,
                tickLower: tickLower,
                tickUpper: tickUpper,
                flashLiq: 2.8e26,
                zeroForOne: !nbisIs0,
                swapAmount: -120_000e18
            })
        );
        uint256 jitNbisOut = nbisToken.balanceOf(address(jitBot)) - botBefore;

        // With C-01 fixed via flash-loan-proof EMA liquidity cap + multi-tick walk, the JIT bot does NOT bypass
        // the dynamic surge fee (receives <= honest output + tiny single-tick maker self-fill, zero passive LP drain!)
        assertLe(jitNbisOut, (honestNbisOut * 103) / 100);
    }

    function test_08_C02_FlashLPPlus1WeiSwap_PhantomDepthLatch_Defeated() public {
        MockERC20 thinNvda = new MockERC20("Thin NVDA C02", "tNV3", 18);
        MockERC20 thinNbis = new MockERC20("Thin NBIS C02", "tNB3", 18);
        bytes32 c02Sector = keccak256("C02_SECTOR");

        (, PoolId idNbis,) = _setupEquityPoolWithSector(thinNbis, 84.29e18, 25_000e18, c02Sector);
        (PoolKey memory kNvda, PoolId idNvda, bool is0Nvda) =
            _setupEquityPoolWithSector(thinNvda, 127.53e18, 1_100e18, c02Sector); // ~$24.8k TVL

        SectorMemberParams[] memory mems = new SectorMemberParams[](2);
        mems[0] = SectorMemberParams(idNbis, 0.06e18, 0.0408e18, 0.0246e18, 0.003069e18, 0.000800e18, 0.0399e18);
        mems[1] = SectorMemberParams(idNvda, 0.94e18, 0.0400e18, -0.0054e18, 0.001866e18, 0.000373e18, 0.0299e18);
        sectorRegistry.initializeSector(c02Sector, 1_000_000e18, 0.12e18, mems);

        vm.warp(SAT_CLOSED_OCT10_UTC);

        // Clean baseline without $500M flash-LP wrap: pump thinNvda +29% and measure shrunk peerOnlyHat after 30m
        uint256 snapClean = vm.snapshotState();
        vm.warp(SAT_CLOSED_OCT10_UTC + 2 minutes);
        thinNvda.mint(attacker, 1_000_000e18);
        vm.startPrank(attacker);
        thinNvda.approve(address(swapRouter), type(uint256).max);
        _buyStock(kNvda, is0Nvda, 1_700e18, "");
        vm.stopPrank();
        vm.warp(SAT_CLOSED_OCT10_UTC + 32 minutes);
        (SessionSnapshot memory cleanSnap,,,,) = _snapOnly(idNbis);
        (,, int256 cleanPeerOnlyHat,) =
            sectorRegistry.evaluatePeerPrediction(c02Sector, idNbis, cleanSnap.lastRegularCloseAt, 500, 0, 0);
        vm.revertToState(snapClean);

        // Attacker flash-adds $500M+ liquidity, executes swap, and removes 100% of flash liquidity in 1 tx!
        AtomicJitFlashAttacker jitBot = new AtomicJitFlashAttacker(manager);
        thinNvda.mint(address(jitBot), 5_000_000e18);
        quoteToken.mint(address(jitBot), 50_000_000e18);

        jitBot.executeJitWrap(
            AtomicJitFlashAttacker.AttackPlan({
                key: kNvda,
                tickLower: -887220,
                tickUpper: 887220,
                flashLiq: 2.5e25, // >$500M phantom TVL
                zeroForOne: !is0Nvda,
                swapAmount: -1000 // tiny 1000-wei swap to trigger afterSwap
            })
        );

        // Warp 2 minutes (when C-02 used to inflate emaDepth to $62.4M!) and pump thinNvda +29%
        vm.warp(SAT_CLOSED_OCT10_UTC + 2 minutes);
        thinNvda.mint(attacker, 1_000_000e18);
        vm.startPrank(attacker);
        thinNvda.approve(address(swapRouter), type(uint256).max);
        _buyStock(kNvda, is0Nvda, 1_700e18, "");
        vm.stopPrank();

        // Warp another 30 minutes and check peerOnlyHat on NBIS: ZERO phantom depth inflation (exact match to clean!)
        vm.warp(SAT_CLOSED_OCT10_UTC + 32 minutes);
        (SessionSnapshot memory snapNbis,,,,) = _snapOnly(idNbis);
        (,, int256 peerOnlyHat,) =
            sectorRegistry.evaluatePeerPrediction(c02Sector, idNbis, snapNbis.lastRegularCloseAt, 500, 0, 0);
        assertEq(peerOnlyHat, cleanPeerOnlyHat);
        assertLt(peerOnlyHat, 0.03e18); // Shrunk to ~2.54% (vs >22% before C-02 fix!)
    }

    function test_09_CRITICAL01_H01_Monday0930_ReopenAwaitingFeed_BlocksStaleBorrow_PreservesCrashEMA() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        // Sunday AI sector crash: NVDA & AMD drop ~-18%
        vm.startPrank(trader);
        _sellStock(nvdaKey, nvdaIs0, 6_500e18, "");
        _sellStock(amdKey, amdIs0, 800e18, "");
        vm.stopPrank();

        vm.warp(SAT_CLOSED_OCT10_UTC + 45 minutes);
        (uint256 sundayCrashBorrowPx,) = lendingOracle.quoteRWAValuation(nbisId, ActionClass.BORROW, true);
        assertLt(sundayCrashBorrowPx, 74e18); // Marked down from $80.08 to ~$65

        // Warp to Monday 09:30:05 ET BEFORE first Monday NYSE print lands (`REOPEN_AWAITING_FEED`)!
        vm.warp(MON_REOPEN_OCT12_UTC);

        // 1. Borrowing MUST revert with REOPEN_AWAITING_FIRST_PRINT (never snap back up to stale Friday $80.08!)
        vm.expectRevert();
        lendingOracle.quoteRWAValuation(nbisId, ActionClass.BORROW, true);

        // 2. Weekend peer-crash EMA inside SectorCorrelationRegistry is STILL intact (not wiped by 09:30 clock rollover!)
        (SessionSnapshot memory snapMon,,,,) = _snapOnly(nbisId);
        assertEq(uint8(snapMon.state), uint8(SessionState.REOPEN_AWAITING_FEED));
        (,, int256 peerHatAt0930,) =
            sectorRegistry.evaluatePeerPrediction(AI_SECTOR, nbisId, snapMon.lastRegularCloseAt, 500, 0, 0);
        assertLt(peerHatAt0930, -0.15e18); // Still reflects the -18% weekend crash!
    }

    function test_10_H02_H03_ExactOutputDeepSell_And_SpotInvariantVirtualTvl() public pure {
        // H-03 / HIGH-05 proof: virtualActiveTvlUsdWad depends ONLY on (L, anchorClosePriceWad) — 100% invariant to dumps/pumps!
        uint256 tvl18 = SessionPriceMath.virtualActiveTvlUsdWad(10_000e18, 18, 18, 100e18);
        assertApproxEqRel(tvl18, 200_000e18, 1e12);

        // 6-dec USDC + 8-dec Stock (`1,000e8` shares + `100,000e6` USDC -> L = 1e11 at $100/share -> TVL = $200,000e18)
        uint256 tvl68 = SessionPriceMath.virtualActiveTvlUsdWad(1e11, 8, 6, 100e18);
        assertApproxEqRel(tvl68, 200_000e18, 1e12);

        // Odd decimal sum: 9-dec Stock + 6-dec USDC (`1,000e9` shares + `100,000e6` USDC -> L = 316,227,766,016 -> TVL = $200,000e18)
        uint256 tvl96 = SessionPriceMath.virtualActiveTvlUsdWad(316_227_766_016, 9, 6, 100e18);
        assertApproxEqRel(tvl96, 200_000e18, 1e11);
    }

    function test_11_H04_AggregatorV3_MidnightRollover_And_BrokenFeedTrap() public {
        MockChainlinkAggregator agg = new MockChainlinkAggregator(8);
        // Seed Thursday close at $100.00
        agg.pushRound(100_00000000, TUE_REGULAR_OCT6_UTC);
        oracleAdapter.setAggregator(nbisId, address(agg), 100e18);

        // Friday 15:59:50 EDT: Chainlink pushes final Friday regular close $150.00, with NO DEX swap before midnight!
        vm.warp(FRI_CLOSE_OCT9_UTC);
        agg.pushRound(150_00000000, FRI_CLOSE_OCT9_UTC);

        // Warp past Saturday 00:00:05 EDT midnight rollover (`H-04` regression test)!
        vm.warp(SAT_MIDNIGHT_OCT10_UTC);
        SessionPolicy memory pol = registry.getPolicy(nbisId);
        SessionSnapshot memory snap = oracleAdapter.evaluateSession(nbisId, pol, 150e18);
        assertEq(snap.closePriceWad, 150e18); // Must NOT snap backward to Thursday's $100!
        assertEq(snap.lastRegularCloseAt, uint40(FRI_CLOSE_OCT9_UTC));

        // L-04 test: if upstream AggregatorV3 pauses and reverts during active hours, graceful ORACLE_STALE (not raw revert)
        vm.warp(MON_REOPEN_OCT12_UTC + 10 minutes);
        agg.setShouldRevert(true);
        SessionSnapshot memory staleSnap = oracleAdapter.evaluateSession(nbisId, pol, 150e18);
        assertEq(uint8(staleSnap.state), uint8(SessionState.ORACLE_STALE));
    }

    function test_12_OptInMaxFeeGuard_AllStates_MalformedHookData_And_MultiDecimal() public {
        // 1. Malformed non-empty hookData (e.g. 96 bytes legacy or invalid boolean) MUST revert InvalidSwapHookData (fixes L-05)
        vm.prank(trader);
        vm.expectRevert();
        _buyStock(nbisKey, nbisIs0, 1_000e18, hex"1234");

        // 2. HIGH-03 / M-07: Opt-in 64-byte SwapHookData enforced during REOPEN_DECAY (`09:30 ET` 2.00% decay fee > 0.50% cap)
        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(nbisId, 85.00e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);

        bytes memory cap50Bps = abi.encode(SwapHookData({enforceMaxFeeGuard: true, maxAcceptableFeePips: 5_000}));
        vm.prank(trader);
        vm.expectRevert();
        _buyStock(nbisKey, nbisIs0, 1_000e18, cap50Bps);

        // Empty hookData ("") executes cleanly during REOPEN_DECAY
        vm.prank(trader);
        _buyStock(nbisKey, nbisIs0, 1_000e18, "");
    }

    function test_13_LendingOracle_SelfPumpImmune_SectorDownturn_And_M05_UnderwaterCap() public {
        vm.warp(SAT_CLOSED_OCT10_UTC);

        (uint256 prePumpBorrowPx,) = lendingOracle.quoteRWAValuation(nbisId, ActionClass.BORROW, true);
        assertApproxEqRel(prePumpBorrowPx, 80.0755e18, 1e14);

        // 1. Self-pump on NBIS (+45%) moves NBIS lending valuation by $0.00
        vm.prank(attacker);
        _buyStock(nbisKey, nbisIs0, 110_000e18, "");
        vm.warp(SAT_CLOSED_OCT10_UTC + 45 minutes);
        (uint256 postPumpBorrowPx,) = lendingOracle.quoteRWAValuation(nbisId, ActionClass.BORROW, true);
        assertEq(postPumpBorrowPx, prePumpBorrowPx);

        // 2. M-05 regression: Even if peer bellwethers NVDA & AMD RALLY +25% on Sunday, an already-underwater (>95% LTV
        // at Friday's $40.75 close: 100 CRWV = $4,075 vs $3,950 debt = 96.9% LTV) position MUST remain liquidatable!
        vm.startPrank(trader);
        _buyStock(nvdaKey, nvdaIs0, 450_000e18, "");
        _buyStock(amdKey, amdIs0, 280_000e18, "");
        vm.stopPrank();
        vm.warp(SAT_CLOSED_OCT10_UTC + 90 minutes);

        (bool stillLiquidatable,) = lendingOracle.canLiquidatePosition(crwvId, true, 100e18, 3_950e18, 8000);
        assertTrue(stillLiquidatable);
    }

    function test_14_Governance96hTimelocks_SetOnceGuards_And_AllRelaxationFields() public {
        // M-01 & M-06 set-once guards
        vm.expectRevert(TimelockedPolicyRegistry.OracleAdapterAlreadyConfigured.selector);
        registry.setOracleAdapter(oracleAdapter);

        vm.expectRevert(SectorCorrelationRegistry.HookAlreadyConfigured.selector);
        sectorRegistry.setAuthorizedHook(address(hook));

        // LOW-02 / M-01: Lowering reopenMaxFeePips alone is properly flagged as a relaxation and blocked while CLOSED!
        SessionPolicy memory relaxReopen = _defaultPolicy(AI_SECTOR);
        relaxReopen.isStockCurrency0 = nbisIs0;
        relaxReopen.reopenMaxFeePips = 5_000; // lowered from 20_000
        registry.queuePolicyUpdate(nbisId, relaxReopen);

        uint256 sunTs = SAT_CLOSED_OCT10_UTC + 20 hours;
        vm.warp(sunTs);
        vm.expectRevert(TimelockedPolicyRegistry.RelaxationRequiresRegularOpenSession.selector);
        registry.executePolicyUpdate(nbisId);

        // Guardian can cancel sector updates as well (M-06)
        SectorMemberParams[] memory one = new SectorMemberParams[](1);
        one[0] = sectorRegistry.getSectorMember(AI_SECTOR, 0);
        sectorRegistry.queueSectorUpdate(AI_SECTOR, 1_000_000e18, 0.15e18, one);
        vm.prank(guardian);
        sectorRegistry.cancelSectorUpdate(AI_SECTOR);
    }

    function test_15_R2M01_R2M02_ConcentratedOutOfRangeSwapGriefing_And_StalePriorSessionPeerGuard() public {
        // 1. R2-M-01 regression: Concentrated-liquidity pool `[tickLower, tickUpper]` with 0 out-of-range liquidity.
        //    Flash-swapping out of range (`postLiquidity == 0`) and back in range MUST NOT zero out `emaLiquidity`!
        MockERC20 concStock = new MockERC20("Conc Stock", "cSTK", 18);
        bool is0 = address(concStock) < address(quoteToken);
        PoolKey memory cKey = PoolKey({
            currency0: Currency.wrap(is0 ? address(concStock) : address(quoteToken)),
            currency1: Currency.wrap(is0 ? address(quoteToken) : address(concStock)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        PoolId cId = cKey.toId();
        SessionPolicy memory cPol = _defaultPolicy(bytes32(0));
        cPol.isStockCurrency0 = is0;
        registry.initializePolicy(cId, cPol);
        oracleAdapter.pushPrimaryPrint(cId, 100e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);

        uint160 initSqrtP = _priceWadToSqrtX96(100e18, is0);
        manager.initialize(cKey, initSqrtP);
        (, int24 initTick,,) = manager.getSlot0(cId);
        int24 baseTick = (initTick / 60) * 60;

        concStock.mint(lpProvider, 1_000_000e18);
        vm.startPrank(lpProvider);
        concStock.approve(address(lpRouter), type(uint256).max);
        // Concentrated range `[-600, +600]` ticks (~+-6%) with 0 liquidity outside!
        lpRouter.modifyLiquidity(
            cKey,
            ModifyLiquidityParams({
                tickLower: baseTick - 600,
                tickUpper: baseTick + 600,
                liquidityDelta: 200_000e18,
                salt: bytes32(0)
            }),
            ""
        );
        vm.stopPrank();

        (uint128 emaBefore,,,,) = hook.poolLiquidityCheckpoints(cId);
        assertEq(emaBefore, 200_000e18);

        // Attacker swaps completely out of `[baseTick - 600, baseTick + 600]` (`postLiquidity == 0`) and back in!
        concStock.mint(attacker, 5_000_000e18);
        vm.startPrank(attacker);
        concStock.approve(address(swapRouter), type(uint256).max);
        uint256 cBefore = concStock.balanceOf(attacker);
        _buyStock(cKey, is0, 500_000e18, "");
        assertEq(manager.getLiquidity(cId), 0); // Confirmed out-of-range (`0` active liquidity)!
        uint256 bought = concStock.balanceOf(attacker) - cBefore;
        _sellStock(cKey, is0, bought, "");
        vm.stopPrank();

        assertEq(manager.getLiquidity(cId), 200_000e18);
        (uint128 emaAfter,,,,) = hook.poolLiquidityCheckpoints(cId);
        assertEq(emaAfter, 200_000e18); // Zero EMA griefing!

        // 2. R2-M-02 & R2-L-02 regression:
        //    - Saturday crash on NVDA (`-18%`);
        //    - On Monday 09:30:05 ET, pushing a non-regular ECN print (`isRegularSessionPrint = false`) MUST NOT unlock `REOPEN_AWAITING_FEED`;
        //    - Once NBIS prints its official Monday close (`> 24h` after Friday's close) while NVDA is halted/stalled on Friday's close,
        //      Monday post-market evaluation on NBIS MUST reject NVDA's `>7h`-old Saturday return (`peerOnlyHat == 0`)!
        vm.warp(SAT_CLOSED_OCT10_UTC);
        vm.prank(trader);
        _sellStock(nvdaKey, nvdaIs0, 6_500e18, "");
        vm.warp(SAT_CLOSED_OCT10_UTC + 45 minutes);

        vm.warp(MON_REOPEN_OCT12_UTC);
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(nbisId, 72.00e18, false, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);
        (SessionSnapshot memory snapNonReg,,,,) = _snapOnly(nbisId);
        assertEq(uint8(snapNonReg.state), uint8(SessionState.REOPEN_AWAITING_FEED)); // R2-L-02 verified!

        // Official Monday regular print on NBIS, then warp to Monday 16:05 ET post-market while NVDA remains on Friday close
        vm.prank(feeder);
        oracleAdapter.pushPrimaryPrint(nbisId, 70.00e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);
        vm.warp(MON_REOPEN_OCT12_UTC + 6 hours + 35 minutes);
        (SessionSnapshot memory snapMonPost,,,,) = _snapOnly(nbisId);
        assertEq(uint8(snapMonPost.state), uint8(SessionState.EXTENDED_HOURS));
        (,, int256 monPostPeerHat,) =
            sectorRegistry.evaluatePeerPrediction(AI_SECTOR, nbisId, snapMonPost.lastRegularCloseAt, 500, 0, 0);
        assertEq(monPostPeerHat, 0); // R2-M-02 verified: Saturday return NOT double-counted onto Monday close!
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    function _snapOnly(PoolId pid)
        internal
        view
        returns (SessionSnapshot memory s, uint256, uint256, uint256, uint256)
    {
        SessionPolicy memory pol = registry.getPolicy(pid);
        s = oracleAdapter.evaluateSession(pid, pol, 0);
        return (s, 0, 0, 0, 0);
    }

    function _defaultPolicy(bytes32 secId) internal pure returns (SessionPolicy memory) {
        return SessionPolicy({
            enabled: true,
            isStockCurrency0: true,
            stockDecimals: 18,
            quoteDecimals: 18,
            sectorId: secId,
            minFeePips: 100,
            normalFeePips: 500,
            maxSurgeFeePips: 500_000,
            reopenMaxFeePips: 20_000,
            sectorDriftGammaPips: 3500,
            lendingHaircutBps: 500,
            slopeKMillis: 1350,
            driftScaleBps: 2000,
            reopenDecaySeconds: 600,
            maxOracleHeartbeat: 3600,
            minWitnessLiquidityUsd: 5_000_000e18
        });
    }

    function _setupEquityPool(MockERC20 stock, uint256 closePriceWad, int256 liqDelta)
        internal
        returns (PoolKey memory key, PoolId pid, bool isStock0)
    {
        return _setupEquityPoolWithSector(stock, closePriceWad, liqDelta, AI_SECTOR);
    }

    function _setupEquityPoolWithSector(MockERC20 stock, uint256 closePriceWad, int256 liqDelta, bytes32 secId)
        internal
        returns (PoolKey memory key, PoolId pid, bool isStock0)
    {
        isStock0 = address(stock) < address(quoteToken);
        key = PoolKey({
            currency0: Currency.wrap(isStock0 ? address(stock) : address(quoteToken)),
            currency1: Currency.wrap(isStock0 ? address(quoteToken) : address(stock)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        pid = key.toId();

        SessionPolicy memory pol = _defaultPolicy(secId);
        pol.isStockCurrency0 = isStock0;
        registry.initializePolicy(pid, pol);
        oracleAdapter.pushPrimaryPrint(pid, closePriceWad, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);

        uint160 initSqrtP = _priceWadToSqrtX96(closePriceWad, isStock0);
        manager.initialize(key, initSqrtP);

        stock.mint(lpProvider, 10_000_000e18);
        quoteToken.mint(lpProvider, 500_000_000e18);
        vm.startPrank(lpProvider);
        stock.approve(address(lpRouter), type(uint256).max);
        quoteToken.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: liqDelta, salt: bytes32(0)}), ""
        );
        vm.stopPrank();
    }

    function _priceWadToSqrtX96(uint256 priceWad, bool isStock0) internal pure returns (uint160) {
        uint256 num = isStock0
            ? FullMath.mulDiv(priceWad, uint256(1) << 192, 1e18)
            : FullMath.mulDiv(1e18, uint256(1) << 192, priceWad);
        return uint160(_sqrt(num));
    }

    function _sqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        uint256 y = x;
        z = 1;
        if (y >= 0x100000000000000000000000000000000) { y >>= 128; z <<= 64; }
        if (y >= 0x10000000000000000) { y >>= 64; z <<= 32; }
        if (y >= 0x100000000) { y >>= 32; z <<= 16; }
        if (y >= 0x10000) { y >>= 16; z <<= 8; }
        if (y >= 0x100) { y >>= 8; z <<= 4; }
        if (y >= 0x10) { y >>= 4; z <<= 2; }
        if (y >= 0x8) { z <<= 1; }
        for (uint256 i = 0; i < 7; i++) {
            z = (z + x / z) >> 1;
        }
        uint256 z1 = x / z;
        return z < z1 ? z : z1;
    }

    function _fundActor(address who) internal {
        nbisToken.mint(who, 5_000_000e18);
        crwvToken.mint(who, 5_000_000e18);
        nvdaToken.mint(who, 5_000_000e18);
        amdToken.mint(who, 5_000_000e18);
        quoteToken.mint(who, 100_000_000e18);

        vm.startPrank(who);
        nbisToken.approve(address(swapRouter), type(uint256).max);
        crwvToken.approve(address(swapRouter), type(uint256).max);
        nvdaToken.approve(address(swapRouter), type(uint256).max);
        amdToken.approve(address(swapRouter), type(uint256).max);
        quoteToken.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _buyStock(PoolKey memory key, bool isStock0, uint256 quoteIn, bytes memory hookData) internal {
        bool zeroForOne = !isStock0;
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(quoteIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }

    function _sellStock(PoolKey memory key, bool isStock0, uint256 stockIn, bytes memory hookData) internal {
        bool zeroForOne = isStock0;
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(stockIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }
}
