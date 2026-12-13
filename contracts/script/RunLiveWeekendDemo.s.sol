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
import {EscrowSettlementVault} from "../src/EscrowSettlementVault.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title RunLiveWeekendDemo
/// @notice Executes an end-to-end live weekend guarded swap & `afterSwapReturnDelta` 80% seller windfall
///         escrow transaction against the deployed Robinhood Chain Testnet (46630) Session-Aware Hook suite.
contract RunLiveWeekendDemo is Script, ISessionTypes {
    using PoolIdLibrary for PoolKey;

    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant REGISTRY = 0x4DC9F046056664bBc67E4f06a1e7e1E44E8B921D;
    address constant ORACLE = 0x6EdC5621593ba24A873ec288900C1EaeB203F972;
    address constant VAULT = 0x4dAE6E797c1CF663618c46052623863baFd23994;
    address constant HOOK = 0xd7C3acB24fAf5da6113A108e12820E166B055Ac4;
    address constant LENDING = 0x6620dAD1EEE69368697F61E4E51B9c8EEeb9022e;

    function run() external {
        uint256 deployerPk = vm.envUint("DEPLOYER_PK");
        address deployer = vm.addr(deployerPk);

        IPoolManager pm = IPoolManager(POOL_MANAGER);
        TimelockedPolicyRegistry registry = TimelockedPolicyRegistry(REGISTRY);
        SessionOracleAdapter oracle = SessionOracleAdapter(ORACLE);
        EscrowSettlementVault vault = EscrowSettlementVault(VAULT);
        SessionAwarePricingHook hook = SessionAwarePricingHook(HOOK);
        SessionLendingOracle lending = SessionLendingOracle(LENDING);

        vm.startBroadcast(deployerPk);

        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(pm);
        PoolSwapTest swapRouter = new PoolSwapTest(pm);

        MockERC20 tokA = new MockERC20("Testnet HIMS Equity", "tHIMS", 18);
        MockERC20 tokB = new MockERC20("Testnet Robinhood USDG", "tUSDG", 18);

        bool isStock0 = address(tokA) < address(tokB);
        Currency c0 = isStock0 ? Currency.wrap(address(tokA)) : Currency.wrap(address(tokB));
        Currency c1 = isStock0 ? Currency.wrap(address(tokB)) : Currency.wrap(address(tokA));

        PoolKey memory key = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(HOOK)
        });
        PoolId pid = key.toId();

        // Empirically calibrated HIMS policy (2,004-closure P98 safeBand = 9.00%, 80% seller escrow)
        registry.initializePolicy(
            pid,
            SessionPolicy({
                enabled: true,
                isStockCurrency0: isStock0,
                stockDecimals: 18,
                quoteDecimals: 18,
                safeBandBps: 900,
                extendedBandBps: 540,
                sellerEscrowRatioBps: 8000,
                normalFeePips: 3000,
                maxSurgeFeePips: 300_000,
                reopenMaxFeePips: 25_000,
                reopenDecaySeconds: 900,
                maxOracleHeartbeat: 300,
                minWitnessLiquidityUsd: 5_000_000e18,
                initialStockReserve: 46_000e18
            })
        );

        // Anchor Friday 16:00 ET NYSE regular close at $28.84 (HIMS historical pre-squeeze close)
        oracle.pushPrimaryPrint(pid, 28.84e18, true, SessionOracleAdapter.StreamStatusOverride.USE_CALENDAR);

        uint160 initSqrtPriceX96 = isStock0
            ? uint160(425478497942450504453349015552) // sqrt(28.84) * 2^96
            : uint160(14753068583996203344430965529); // (1 / sqrt(28.84)) * 2^96
        pm.initialize(key, initSqrtPriceX96);

        tokA.mint(deployer, 1_000_000e18);
        tokB.mint(deployer, 30_000_000e18);
        tokA.approve(address(lpRouter), type(uint256).max);
        tokB.approve(address(lpRouter), type(uint256).max);
        tokA.approve(address(swapRouter), type(uint256).max);
        tokB.approve(address(swapRouter), type(uint256).max);

        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: 250_000e18,
                salt: bytes32(0)
            }),
            ""
        );

        bytes memory buyerOptInAndLock = abi.encode(
            SwapHookData({beneficiary: deployer, confirmOffHoursPremium: true, lockForBuyerProtection: true})
        );
        // 1. Live Weekend Rally Buy: pushes spot from $28.84 well past $31.4356 safeCeiling & locks buyer shares
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: !isStock0,
                amountSpecified: -750_000e18,
                sqrtPriceLimitX96: !isStock0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            buyerOptInAndLock
        );

        bytes memory sellerHookData = abi.encode(
            SwapHookData({beneficiary: deployer, confirmOffHoursPremium: true, lockForBuyerProtection: false})
        );
        // 2. Live Weekend Seller Windfall Dump: sells 4,000 tHIMS into the spike -> 80% excess escrowed in Vault
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: isStock0,
                amountSpecified: -4_000e18,
                sqrtPriceLimitX96: isStock0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            sellerHookData
        );

        vm.stopBroadcast();

        (, uint256 spotAfterWad, uint256 ceilingWad, uint24 surgeFeePips,) = hook.previewSessionState(key);
        (uint256 borrowPriceWad,) = lending.quoteRWAValuation(pid, ActionClass.BORROW, true);
        uint256 vaultQuoteLocked = tokB.balanceOf(address(vault));

        console2.log("Live Weekend Demo Executed on Robinhood Testnet (46630):");
        console2.log("  tHIMS Token:            ", address(tokA));
        console2.log("  tUSDG Token:            ", address(tokB));
        console2.log("  Safe Ceiling (WAD):     ", ceilingWad);
        console2.log("  Post-Rally Spot (WAD):  ", spotAfterWad);
        console2.log("  Active Surge Fee (pips):", surgeFeePips);
        console2.log("  Escrowed tUSDG in Vault:", vaultQuoteLocked);
        console2.log("  Isolated Borrow Price:  ", borrowPriceWad);
    }
}
