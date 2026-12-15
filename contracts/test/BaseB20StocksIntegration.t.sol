// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";

import {ISessionTypes} from "../src/interfaces/ISessionTypes.sol";
import {SessionPriceMath} from "../src/libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter, IAggregatorV3} from "../src/oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../src/oracle/SectorCorrelationRegistry.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title BaseB20StocksIntegrationTest
/// @notice Verifies Base Network (`8453` / `84532`) 24/7 Tokenized Stocks geometry:
///         1) 6-decimal `USDC` (`currency0 = 0x833589...`) paired with 8-decimal Coinbase `B20` Stock tokens
///            (`currency1 = 0xb20000...`, `isStockCurrency0 = false`) — exact `sqrtPriceX96` & spot-invariant TVL.
///         2) ERC-8021 Schema 0 Base Builder Code (`bc_74vt82c6`) calldata suffix compatibility across
///            Uniswap v4 swaps and `SessionLendingOracle` Morpho/Aave collateral valuation calls.
///         3) Live Base Mainnet (`8453`) fork compatibility against canonical Uniswap v4 `PoolManager`
///            (`0x498581fF718922c3f8e6A244956aF099B2652b2b`) and Coinbase Chainlink NAV feeds (`NVDAc`, `INTCc`).
contract BaseB20StocksIntegrationTest is Test, ISessionTypes {
    using PoolIdLibrary for PoolKey;

    // Exact ERC-8021 Schema 0 trailer for registered Base Builder Code `bc_74vt82c6`
    bytes constant ERC8021_BC_74VT82C6_SUFFIX = hex"62635f37347674383263360b0080218021802180218021802180218021";

    // Base Mainnet canonical addresses (used when forked on chainid == 8453, or etched at matching addresses locally)
    address constant BASE_USDC_ADDR = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant B20_INTCC_ADDR = 0xB2000000000000000000004AFF16039bA04bdFBc;
    address constant B20_NVDAC_ADDR = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant BASE_MAINNET_PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address constant NAV_NVDAC_FEED = 0x04689a41629776563E6822F76f2e57D148d28513;
    address constant NAV_INTCC_FEED = 0xAB657C39bac0D5886250D70849e2E3E008F2EECB;

    uint160 constant HOOK_FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    IPoolManager pm;
    PoolModifyLiquidityTest lpRouter;
    PoolSwapTest swapRouter;

    TimelockedPolicyRegistry registry;
    SessionOracleAdapter oracle;
    SectorCorrelationRegistry sectorReg;
    SessionAwarePricingHook hook;
    SessionLendingOracle lending;

    MockERC20 usdc6;
    MockERC20 intcB20;
    MockERC20 nvdaB20;

    PoolKey intcKey;
    PoolKey nvdaKey;
    bytes32 constant BASE_SECTOR_ID = keccak256("BASE_B20_SEMICONDUCTOR_V31");

    function setUp() public {
        if (block.chainid != 8453) {
            // Friday Oct 9, 2026 15:55 EDT -> regular session close print
            vm.warp(1791575700);
            pm = new PoolManager(address(this));
        } else {
            pm = IPoolManager(BASE_MAINNET_PM);
        }

        lpRouter = new PoolModifyLiquidityTest(pm);
        swapRouter = new PoolSwapTest(pm);

        registry = new TimelockedPolicyRegistry(address(this), address(this), 96 hours);
        oracle = new SessionOracleAdapter(address(this), address(this));
        sectorReg = new SectorCorrelationRegistry(pm, registry, oracle, address(this), 96 hours);
        lending = new SessionLendingOracle(registry, oracle, sectorReg);
        registry.setOracleAdapter(oracle);

        uint256 hLow = (uint256(1) << 0) | (uint256(1) << 18) | (uint256(1) << 46) | (uint256(1) << 92)
            | (uint256(1) << 144) | (uint256(1) << 169) | (uint256(1) << 183) | (uint256(1) << 249);
        uint256 hHigh = (uint256(1) << (329 - 256)) | (uint256(1) << (358 - 256));
        uint256 eHigh = (uint256(1) << (330 - 256)) | (uint256(1) << (357 - 256));
        oracle.setYearlyCalendarBitmaps(2026, hLow, hHigh, 0, eHigh);

        address hookAddr = address(uint160(0xbeeF000000000000000000000000000000000000) | HOOK_FLAGS);
        deployCodeTo(
            "SessionAwarePricingHook.sol:SessionAwarePricingHook",
            abi.encode(pm, registry, oracle, sectorReg, true),
            hookAddr
        );
        hook = SessionAwarePricingHook(hookAddr);
        sectorReg.setAuthorizedHook(hookAddr);

        // Deploy 6-dec USDC and 8-dec B20 stocks at addresses preserving Base ordering (0x8335... < 0xb200...)
        MockERC20 tmpUsdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 tmpIntc = new MockERC20("Coinbase Intel B20", "INTCc", 8);
        MockERC20 tmpNvda = new MockERC20("Coinbase NVIDIA B20", "NVDAc", 8);

        address simUsdc = address(0x8335000000000000000000000000000000000001);
        address simIntc = address(0xb200000000000000000000000000000000000001);
        address simNvda = address(0xB200000000000000000000000000000000000002);
        vm.etch(simUsdc, address(tmpUsdc).code);
        vm.etch(simIntc, address(tmpIntc).code);
        vm.etch(simNvda, address(tmpNvda).code);
        usdc6 = MockERC20(simUsdc);
        intcB20 = MockERC20(simIntc);
        nvdaB20 = MockERC20(simNvda);

        usdc6.mint(address(this), 500_000_000e6);
        intcB20.mint(address(this), 50_000_000e8);
        nvdaB20.mint(address(this), 50_000_000e8);

        usdc6.approve(address(lpRouter), type(uint256).max);
        intcB20.approve(address(lpRouter), type(uint256).max);
        nvdaB20.approve(address(lpRouter), type(uint256).max);
        usdc6.approve(address(swapRouter), type(uint256).max);
        intcB20.approve(address(swapRouter), type(uint256).max);
        nvdaB20.approve(address(swapRouter), type(uint256).max);

        intcKey = _initBaseB20Pool(address(intcB20), 52.15e18);
        nvdaKey = _initBaseB20Pool(address(nvdaB20), 123.50e18);

        // Provide ~$400k active depth to INTCc/USDC and ~$6M active depth to NVDAc/USDC
        // For 6-dec USDC + 8-dec B20 Stock: 2 * L * 10^{-7} * sqrt(P) = TVL -> L = TVL * 10^7 / (2 * sqrt(P))
        lpRouter.modifyLiquidity(
            intcKey,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: int256(uint256(277_000_000_000)),
                salt: bytes32(0)
            }),
            ""
        );
        lpRouter.modifyLiquidity(
            nvdaKey,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: int256(uint256(2_700_000_000_000)),
                salt: bytes32(0)
            }),
            ""
        );

        SectorMemberParams[] memory members = new SectorMemberParams[](2);
        members[0] = SectorMemberParams({
            poolId: intcKey.toId(),
            advWeightWad: 0.0648e18,
            factor1LoadingWad: 0.0265e18,
            factor2LoadingWad: 0.0158e18,
            totalVarWad: 0.001480e18,
            idioVarWad: 0.000590e18,
            residScaleSigmaWad: 0.0315e18
        });
        members[1] = SectorMemberParams({
            poolId: nvdaKey.toId(),
            advWeightWad: 0.9352e18,
            factor1LoadingWad: 0.0400e18,
            factor2LoadingWad: -0.0054e18,
            totalVarWad: 0.001868e18,
            idioVarWad: 0.000374e18,
            residScaleSigmaWad: 0.0299e18
        });
        sectorReg.initializeSector(BASE_SECTOR_ID, 1_000_000e18, 0.12e18, members);
    }

    function test_01_BaseB20_6And8DecimalSpotAndTvlParity() public view {
        (, uint256 intcSpotWad, uint256 intcFairWad,,,) = hook.previewSessionState(intcKey);
        (, uint256 nvdaSpotWad, uint256 nvdaFairWad,,,) = hook.previewSessionState(nvdaKey);

        assertApproxEqRel(intcSpotWad, 52.15e18, 0.0005e18);
        assertApproxEqRel(intcFairWad, 52.15e18, 0.0005e18);
        assertApproxEqRel(nvdaSpotWad, 123.50e18, 0.0005e18);
        assertApproxEqRel(nvdaFairWad, 123.50e18, 0.0005e18);

        // Verify 6-dec USDC + 8-dec B20 virtualActiveTvlUsdWad exact scaling (~$400k INTCc, ~$6.0M NVDAc)
        uint256 intcTvl = SessionPriceMath.virtualActiveTvlUsdWad(277_000_000_000, 8, 6, 52.15e18);
        uint256 nvdaTvl = SessionPriceMath.virtualActiveTvlUsdWad(2_700_000_000_000, 8, 6, 123.50e18);
        assertApproxEqRel(intcTvl, 400_077e18, 0.002e18);
        assertApproxEqRel(nvdaTvl, 6_001_000e18, 0.002e18);
    }

    function test_02_BaseB20_Erc8021BuilderCodeSuffixSwapAndMorphoLendingIsolation() public {
        // Switch both pools to weekend CLOSED session and let 20 minutes pass so EMA depth settles cleanly
        oracle.pushPrimaryPrint(intcKey.toId(), 52.15e18, false, SessionOracleAdapter.StreamStatusOverride.STREAM_CLOSED);
        oracle.pushPrimaryPrint(nvdaKey.toId(), 123.50e18, false, SessionOracleAdapter.StreamStatusOverride.STREAM_CLOSED);
        vm.warp(block.timestamp + 25 minutes);

        // Buy INTCc (`currency1`) with 45,000 USDC (`currency0`, 6 decimals -> zeroForOne = true, exact input -45_000e6)
        // Appending our 29-byte ERC-8021 Schema 0 Base Builder Code (`bc_74vt82c6`) directly onto transaction calldata!
        bytes memory rawSwapCall = abi.encodeCall(
            PoolSwapTest.swap,
            (
                intcKey,
                SwapParams({
                    zeroForOne: true,
                    amountSpecified: -45_000e6,
                    sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
                }),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                bytes("")
            )
        );
        bytes memory attributedSwapCall = abi.encodePacked(rawSwapCall, ERC8021_BC_74VT82C6_SUFFIX);

        (bool okSwap,) = address(swapRouter).call(attributedSwapCall);
        assertTrue(okSwap, "ERC-8021 attributed swap on Base 6/8-dec B20 pool must succeed cleanly");

        (, uint256 postSpotWad, uint256 fairWad, int256 zWad, uint24 buyFeePips, uint24 sellFeePips) =
            hook.previewSessionState(intcKey);

        // Solo INTCc pump (> +20%) while bellwether NVDAc stayed flat -> high surge buy fee, 1 bp mean-reversion sell fee
        assertGt(postSpotWad, 63e18);
        assertLt(fairWad, 53.5e18);
        assertGt(zWad, 5e18);
        assertGt(buyFeePips, 100_000);
        assertEq(sellFeePips, 100);

        // Query SessionLendingOracle with ERC-8021 attributed calldata: 0 wei self-pump collateral inflation for Base Morpho Blue
        bytes memory attributedLendCall = abi.encodePacked(
            abi.encodeCall(SessionLendingOracle.quoteRWAValuation, (intcKey.toId(), ActionClass.BORROW, true)),
            ERC8021_BC_74VT82C6_SUFFIX
        );
        (bool okLend, bytes memory lendRet) = address(lending).staticcall(attributedLendCall);
        assertTrue(okLend, "ERC-8021 attributed lending oracle call must succeed");
        (uint256 borrowPriceWad,) = abi.decode(lendRet, (uint256, uint256));
        assertEq(borrowPriceWad, (52.15e18 * 9500) / 10_000, "Zero self-pump collateral inflation on Base Morpho oracle");
    }

    function test_03_BaseMainnetFork_LiveCoinbaseNavFeedsWhenForked() public {
        if (block.chainid != 8453) {
            // Offline deterministic run passes immediately; live fork run (`--fork-url https://mainnet.base.org`) exercises real feeds
            return;
        }
        (, int256 nvdaAns,, uint256 nvdaUpd,) = IAggregatorV3(NAV_NVDAC_FEED).latestRoundData();
        (, int256 intcAns,, uint256 intcUpd,) = IAggregatorV3(NAV_INTCC_FEED).latestRoundData();
        assertEq(IAggregatorV3(NAV_NVDAC_FEED).decimals(), 8);
        assertEq(IAggregatorV3(NAV_INTCC_FEED).decimals(), 8);
        assertGt(nvdaAns, 10e8);
        assertGt(intcAns, 5e8);
        assertGt(nvdaUpd, 1_700_000_000);
        assertGt(intcUpd, 1_700_000_000);

        PoolKey memory liveNvdaKey = PoolKey({
            currency0: Currency.wrap(BASE_USDC_ADDR),
            currency1: Currency.wrap(B20_NVDAC_ADDR),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        uint256 liveNvdaWad = uint256(nvdaAns) * 1e10;
        registry.initializePolicy(
            liveNvdaKey.toId(),
            SessionPolicy({
                enabled: true,
                isStockCurrency0: false,
                stockDecimals: 8,
                quoteDecimals: 6,
                sectorId: bytes32(0),
                minFeePips: 100,
                normalFeePips: 500,
                maxSurgeFeePips: 500_000,
                reopenMaxFeePips: 20_000,
                sectorDriftGammaPips: 3500,
                lendingHaircutBps: 500,
                slopeKMillis: 1350,
                driftScaleBps: 2000,
                reopenDecaySeconds: 600,
                maxOracleHeartbeat: 86_400,
                minWitnessLiquidityUsd: 2_000_000e18
            })
        );
        oracle.setAggregator(liveNvdaKey.toId(), NAV_NVDAC_FEED, liveNvdaWad);
        (uint256 borrowValuationWad,) = lending.quoteRWAValuation(liveNvdaKey.toId(), ActionClass.BORROW, true);
        assertApproxEqRel(borrowValuationWad, (liveNvdaWad * 9500) / 10_000, 0.05e18);
    }

    function _initBaseB20Pool(address b20Stock, uint256 closePriceWad) internal returns (PoolKey memory key) {
        // currency0 = USDC (6 dec), currency1 = B20 Stock (8 dec) -> isStockCurrency0 = false
        key = PoolKey({
            currency0: Currency.wrap(address(usdc6)),
            currency1: Currency.wrap(b20Stock),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        PoolId pid = key.toId();
        registry.initializePolicy(
            pid,
            SessionPolicy({
                enabled: true,
                isStockCurrency0: false,
                stockDecimals: 8,
                quoteDecimals: 6,
                sectorId: BASE_SECTOR_ID,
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
                minWitnessLiquidityUsd: 2_000_000e18
            })
        );
        oracle.pushPrimaryPrint(pid, closePriceWad, true, SessionOracleAdapter.StreamStatusOverride.STREAM_REGULAR);

        // currency1_raw / currency0_raw = (10^8) / (P_usd * 10^6) = 100e18 / closePriceWad
        // sqrtPriceX96 = sqrt((100e18 << 192) / closePriceWad)
        uint256 ratioX192 = FullMath.mulDiv(100e18, uint256(1) << 192, closePriceWad);
        uint160 sqrtPriceX96 = uint160(_sqrt256(ratioX192));
        pm.initialize(key, sqrtPriceX96);
    }

    function _sqrt256(uint256 x) internal pure returns (uint256 z) {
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
}
