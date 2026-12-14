// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";

import {ISessionTypes} from "../src/interfaces/ISessionTypes.sol";
import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../src/oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../src/oracle/SectorCorrelationRegistry.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title RunLiveWeekendDemo
/// @notice Demonstrates V3.1 Zero-Custody Continuous Peer-Correlation Pricing (`NBIS` + `NVDA` AI Sector Basket)
///         on Robinhood Chain Testnet (46630). Uses a block-salted `sectorId` so repeat demo runs never collide (I-04).
contract RunLiveWeekendDemo is Script, ISessionTypes {
    using PoolIdLibrary for PoolKey;

    function run() external {
        uint256 deployerPk = vm.envUint("DEPLOYER_PK");
        address deployer = vm.addr(deployerPk);
        bytes32 demoSectorId = keccak256(abi.encodePacked("SECTOR_AI_COMPUTE_DEMO", block.timestamp, block.number));

        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        TimelockedPolicyRegistry registry = TimelockedPolicyRegistry(vm.envAddress("POLICY_REGISTRY"));
        SessionOracleAdapter oracle = SessionOracleAdapter(vm.envAddress("SESSION_ORACLE"));
        SectorCorrelationRegistry sectorReg = SectorCorrelationRegistry(vm.envAddress("SECTOR_REGISTRY"));
        SessionAwarePricingHook hook = SessionAwarePricingHook(vm.envAddress("SESSION_HOOK"));
        SessionLendingOracle lending = SessionLendingOracle(vm.envAddress("LENDING_ORACLE"));

        vm.startBroadcast(deployerPk);

        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(pm);
        PoolSwapTest swapRouter = new PoolSwapTest(pm);

        MockERC20 nbis = new MockERC20("Testnet Nebius AI", "tNBIS", 18);
        MockERC20 nvda = new MockERC20("Testnet NVIDIA", "tNVDA", 18);
        MockERC20 usdg = new MockERC20("Testnet Robinhood USDG", "tUSDG", 18);

        (PoolKey memory nbisKey, bool nbis0) =
            _initStockPool(pm, registry, oracle, address(hook), address(nbis), address(usdg), 84.29e18, demoSectorId);
        (PoolKey memory nvdaKey, bool nvda0) =
            _initStockPool(pm, registry, oracle, address(hook), address(nvda), address(usdg), 127.53e18, demoSectorId);

        nbis.mint(deployer, 2_000_000e18);
        nvda.mint(deployer, 2_000_000e18);
        usdg.mint(deployer, 100_000_000e18);
        nbis.approve(address(lpRouter), type(uint256).max);
        nvda.approve(address(lpRouter), type(uint256).max);
        usdg.approve(address(lpRouter), type(uint256).max);
        nbis.approve(address(swapRouter), type(uint256).max);
        nvda.approve(address(swapRouter), type(uint256).max);
        usdg.approve(address(swapRouter), type(uint256).max);

        lpRouter.modifyLiquidity(
            nbisKey,
            ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: 50_000e18, salt: bytes32(0)}),
            ""
        );
        lpRouter.modifyLiquidity(
            nvdaKey,
            ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: 800_000e18, salt: bytes32(0)}),
            ""
        );

        SectorMemberParams[] memory members = new SectorMemberParams[](2);
        members[0] = SectorMemberParams({
            poolId: nbisKey.toId(),
            advWeightWad: 0.0621e18,
            factor1LoadingWad: 0.0408e18,
            factor2LoadingWad: 0.0246e18,
            totalVarWad: 0.003069e18,
            idioVarWad: 0.000800e18,
            residScaleSigmaWad: 0.0399e18
        });
        members[1] = SectorMemberParams({
            poolId: nvdaKey.toId(),
            advWeightWad: 0.9379e18,
            factor1LoadingWad: 0.0400e18,
            factor2LoadingWad: -0.0054e18,
            totalVarWad: 0.001866e18,
            idioVarWad: 0.000373e18,
            residScaleSigmaWad: 0.0299e18
        });
        sectorReg.initializeSector(demoSectorId, 1_000_000e18, 0.12e18, members);

        // Transition demo pools into off-hours CLOSED state so the demo swap exercises the full weekend peer-correlation curve 24/7
        oracle.pushPrimaryPrint(nbisKey.toId(), 84.29e18, false, SessionOracleAdapter.StreamStatusOverride.STREAM_CLOSED);
        oracle.pushPrimaryPrint(nvdaKey.toId(), 127.53e18, false, SessionOracleAdapter.StreamStatusOverride.STREAM_CLOSED);

        swapRouter.swap(
            nbisKey,
            SwapParams({
                zeroForOne: !nbis0,
                amountSpecified: -120_000e18,
                sqrtPriceLimitX96: !nbis0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );

        vm.stopBroadcast();

        (, uint256 spotWad, uint256 fairWad, int256 zWad, uint24 buyFeePips, uint24 sellFeePips) =
            hook.previewSessionState(nbisKey);
        (uint256 lendingPriceWad,) = lending.quoteRWAValuation(nbisKey.toId(), ActionClass.BORROW, true);

        console2.log("V3.1 Continuous Peer-Fee Demo Executed:");
        console2.log("  tNBIS Token:                  ", address(nbis));
        console2.log("  tNVDA Token:                  ", address(nvda));
        console2.log("  tUSDG Token:                  ", address(usdg));
        console2.log("  NBIS Post-Pump Spot (WAD):    ", spotWad);
        console2.log("  Sector Predicted Fair (WAD):  ", fairWad);
        console2.log("  Standardized Z-Score (WAD):   ", zWad);
        console2.log("  Marginal Buy Fee (pips):      ", buyFeePips);
        console2.log("  Mean-Reversion Sell Fee(pips):", sellFeePips);
        console2.log("  Isolated Lending Price (WAD): ", lendingPriceWad);
    }

    function _initStockPool(
        IPoolManager pm,
        TimelockedPolicyRegistry registry,
        SessionOracleAdapter oracle,
        address hookAddr,
        address stock,
        address quote,
        uint256 closeWad,
        bytes32 secId
    ) internal returns (PoolKey memory key, bool isStock0) {
        isStock0 = stock < quote;
        key = PoolKey({
            currency0: Currency.wrap(isStock0 ? stock : quote),
            currency1: Currency.wrap(isStock0 ? quote : stock),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(hookAddr)
        });
        PoolId pid = key.toId();
        registry.initializePolicy(
            pid,
            SessionPolicy({
                enabled: true,
                isStockCurrency0: isStock0,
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
                maxOracleHeartbeat: 300,
                minWitnessLiquidityUsd: 5_000_000e18
            })
        );
        oracle.pushPrimaryPrint(pid, closeWad, true, SessionOracleAdapter.StreamStatusOverride.STREAM_REGULAR);

        uint160 sqrtP;
        if (closeWad == 84.29e18) {
            sqrtP = isStock0
                ? uint160(727391519991167580358632744171)
                : uint160(8629627219129457993572792099);
        } else {
            sqrtP = isStock0
                ? uint160(894688894885858585252797538231)
                : uint160(7016025148155745539155068186);
        }
        pm.initialize(key, sqrtP);
    }
}
