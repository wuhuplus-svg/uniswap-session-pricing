// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";

import {ISessionTypes} from "../src/interfaces/ISessionTypes.sol";
import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter, IAggregatorV3} from "../src/oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../src/oracle/SectorCorrelationRegistry.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title DeployBaseStocks
/// @notice Deploys the Audited V3.1 Zero-Custody Continuous Peer-Correlation Pricing Hook (`0x15C0`) and
///         Self-Pump-Immune `SessionLendingOracle` on Base Mainnet (`8453`) or Base Sepolia (`84532`).
///         On Base Mainnet (`8453`), automatically pre-configures policies and official Coinbase Chainlink NAV
///         feeds for 8-decimal B20 Tokenized Stocks (`NVDAc`, `INTCc`, `MSFTc`, `GOOGLc`) paired with 6-decimal `USDC`.
/// @dev Official registered Base Builder Code (`ERC-8021` Schema 0): `bc_74vt82c6`
///      Encoded calldata suffix: `0x62635f37347674383263360b0080218021802180218021802180218021`
contract DeployBaseStocks is Script, ISessionTypes {
    using PoolIdLibrary for PoolKey;

    address constant DETERMINISTIC_CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    // Canonical Uniswap v4 PoolManagers on Base
    address constant BASE_MAINNET_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address constant BASE_SEPOLIA_POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    // Canonical Base Mainnet (8453) USDC (6 decimals) & Coinbase B20 Tokenized Stocks (8 decimals) + Chainlink NAV feeds
    address constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant B20_NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant NAV_NVDAC = 0x04689a41629776563E6822F76f2e57D148d28513;
    address constant B20_INTCC = 0xB2000000000000000000004AFF16039bA04bdFBc;
    address constant NAV_INTCC = 0xAB657C39bac0D5886250D70849e2E3E008F2EECB;
    address constant B20_MSFTC = 0xB200000000000000000000Ab99cFa739E253872B;
    address constant NAV_MSFTC = 0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c;
    address constant B20_GOOGLC = 0xb2000000000000000000002D0BA3164cc74f58B7;
    address constant NAV_GOOGLC = 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2;

    uint160 constant REQUIRED_HOOK_FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    function run() external {
        require(DETERMINISTIC_CREATE2_FACTORY.code.length > 0, "Missing canonical CREATE2 factory");

        uint256 deployerPk = vm.envUint("DEPLOYER_PK");
        address deployer = vm.addr(deployerPk);
        address coldAdmin = vm.envOr("ADMIN_ADDRESS", deployer);
        address guardianAddr = vm.envOr("GUARDIAN_ADDRESS", deployer);
        address feederAddr = vm.envOr("ORACLE_FEEDER_ADDRESS", deployer);

        address defaultPm = block.chainid == 8453
            ? BASE_MAINNET_POOL_MANAGER
            : (block.chainid == 84532 ? BASE_SEPOLIA_POOL_MANAGER : address(0));
        address poolManagerAddr = vm.envOr("POOL_MANAGER", defaultPm);
        require(poolManagerAddr != address(0), "Unsupported chainId: pass POOL_MANAGER explicitly");
        IPoolManager pm = IPoolManager(poolManagerAddr);

        vm.startBroadcast(deployerPk);

        TimelockedPolicyRegistry registry = new TimelockedPolicyRegistry(deployer, guardianAddr, 96 hours);
        SessionOracleAdapter oracleAdapter = new SessionOracleAdapter(deployer, feederAddr);
        SectorCorrelationRegistry sectorRegistry =
            new SectorCorrelationRegistry(pm, registry, oracleAdapter, deployer, 96 hours);
        SessionLendingOracle lendingOracle = new SessionLendingOracle(registry, oracleAdapter, sectorRegistry);

        registry.setOracleAdapter(oracleAdapter);

        oracleAdapter.setYearlyCalendarBitmaps(2026, _nyse2026Low(), _nyse2026High(), 0, _nyse2026EarlyHigh());
        oracleAdapter.setYearlyCalendarBitmaps(2027, _nyse2027Low(), _nyse2027High(), 0, _nyse2027EarlyHigh());

        bytes memory constructorArgs = abi.encode(pm, registry, oracleAdapter, sectorRegistry, true);
        bytes32 initCodeHash = keccak256(abi.encodePacked(type(SessionAwarePricingHook).creationCode, constructorArgs));
        (bytes32 salt, address expectedHookAddr) = _mineSalt(DETERMINISTIC_CREATE2_FACTORY, initCodeHash);

        SessionAwarePricingHook hook =
            new SessionAwarePricingHook{salt: salt}(pm, registry, oracleAdapter, sectorRegistry, true);
        require(address(hook) == expectedHookAddr, "CREATE2 hook address mismatch");

        sectorRegistry.setAuthorizedHook(address(hook));

        // If deploying on Base Mainnet (8453) and WIRE_BASE_B20_POLICIES=true, register the 4-stock AI/Semiconductor B20 basket
        PoolKey memory nvdaKey;
        PoolKey memory intcKey;
        PoolKey memory msftKey;
        PoolKey memory googlKey;
        bool wiredBaseB20 = block.chainid == 8453 && vm.envOr("WIRE_BASE_B20_POLICIES", true);
        if (wiredBaseB20) {
            bool initPools = vm.envOr("INIT_BASE_B20_POOLS", true);
            bytes32 sectorId = keccak256("BASE_B20_AI_TECH_V31");
            PoolId nvdaPid;
            PoolId intcPid;
            PoolId msftPid;
            PoolId googlPid;
            (nvdaPid, nvdaKey) =
                _wireBaseB20Stock(pm, registry, oracleAdapter, address(hook), B20_NVDAC, NAV_NVDAC, sectorId, initPools);
            (intcPid, intcKey) =
                _wireBaseB20Stock(pm, registry, oracleAdapter, address(hook), B20_INTCC, NAV_INTCC, sectorId, initPools);
            (msftPid, msftKey) =
                _wireBaseB20Stock(pm, registry, oracleAdapter, address(hook), B20_MSFTC, NAV_MSFTC, sectorId, initPools);
            (googlPid, googlKey) =
                _wireBaseB20Stock(pm, registry, oracleAdapter, address(hook), B20_GOOGLC, NAV_GOOGLC, sectorId, initPools);

            SectorMemberParams[] memory members = new SectorMemberParams[](4);
            // Strictly OOS-verified 1-Factor (`factor2LoadingWad = 0` prevents small-basket N<=4 contrast overfitting)
            // calibrated on 250 NYSE/Nasdaq trading days with bootstrap L0 = $150,000 for Base's current B20 pool depth
            members[0] = SectorMemberParams({
                poolId: intcPid,
                advWeightWad: 0.094358e18,
                factor1LoadingWad: 0.021527e18,
                factor2LoadingWad: 0,
                totalVarWad: 0.0014710e18,
                idioVarWad: 0.0010075e18,
                residScaleSigmaWad: 0.034201e18
            });
            members[1] = SectorMemberParams({
                poolId: nvdaPid,
                advWeightWad: 0.605865e18,
                factor1LoadingWad: 0.041403e18,
                factor2LoadingWad: 0,
                totalVarWad: 0.0019006e18,
                idioVarWad: 0.0003801e18,
                residScaleSigmaWad: 0.030204e18
            });
            members[2] = SectorMemberParams({
                poolId: msftPid,
                advWeightWad: 0.169640e18,
                factor1LoadingWad: 0.005288e18,
                factor2LoadingWad: 0,
                totalVarWad: 0.0001566e18,
                idioVarWad: 0.0001287e18,
                residScaleSigmaWad: 0.011766e18
            });
            members[3] = SectorMemberParams({
                poolId: googlPid,
                advWeightWad: 0.130137e18,
                factor1LoadingWad: 0.007786e18,
                factor2LoadingWad: 0,
                totalVarWad: 0.0002405e18,
                idioVarWad: 0.0001799e18,
                residScaleSigmaWad: 0.014180e18
            });
            uint128 baseDepthRefL0Wad = uint128(vm.envOr("BASE_DEPTH_REF_L0_WAD", uint256(150_000e18)));
            sectorRegistry.initializeSector(sectorId, baseDepthRefL0Wad, 0.12e18, members);
        }

        if (coldAdmin != deployer) {
            registry.transferOwnership(coldAdmin);
            oracleAdapter.transferOwnership(coldAdmin);
            sectorRegistry.transferOwnership(coldAdmin);
        }

        vm.stopBroadcast();

        console2.log("Base 24/7 Tokenized Stocks V3.1 Zero-Custody Deployment Complete:");
        console2.log("  Chain ID:                 ", block.chainid);
        console2.log("  Base Builder Code:         bc_74vt82c6 (ERC-8021 Schema 0)");
        console2.log("  TimelockedPolicyRegistry: ", address(registry));
        console2.log("  SessionOracleAdapter:     ", address(oracleAdapter));
        console2.log("  SectorCorrelationRegistry:", address(sectorRegistry));
        console2.log("  SessionAwarePricingHook:  ", address(hook));
        console2.log("  SessionLendingOracle:     ", address(lendingOracle));

        if (wiredBaseB20) {
            _logBaseB20Snapshot("NVDAc ", hook, lendingOracle, nvdaKey);
            _logBaseB20Snapshot("INTCc ", hook, lendingOracle, intcKey);
            _logBaseB20Snapshot("MSFTc ", hook, lendingOracle, msftKey);
            _logBaseB20Snapshot("GOOGLc", hook, lendingOracle, googlKey);
        }
    }

    function _wireBaseB20Stock(
        IPoolManager pm,
        TimelockedPolicyRegistry registry,
        SessionOracleAdapter oracleAdapter,
        address hookAddr,
        address b20Stock,
        address navFeed,
        bytes32 sectorId,
        bool initPool
    ) internal returns (PoolId pid, PoolKey memory key) {
        // Base USDC (0x8335...) < all Base B20 precompiles (0xb200...), so currency0 = USDC (6 dec), currency1 = B20 (8 dec)
        bool isStock0 = b20Stock < BASE_USDC;
        key = PoolKey({
            currency0: Currency.wrap(isStock0 ? b20Stock : BASE_USDC),
            currency1: Currency.wrap(isStock0 ? BASE_USDC : b20Stock),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(hookAddr)
        });
        pid = key.toId();

        registry.initializePolicy(
            pid,
            SessionPolicy({
                enabled: true,
                isStockCurrency0: isStock0,
                stockDecimals: 8,
                quoteDecimals: 6,
                sectorId: sectorId,
                minFeePips: 100,
                normalFeePips: 500,
                maxSurgeFeePips: 500_000,
                reopenMaxFeePips: 20_000,
                sectorDriftGammaPips: 3500,
                lendingHaircutBps: 500,
                slopeKMillis: 1350,
                driftScaleBps: 2000,
                reopenDecaySeconds: 600,
                // Coinbase B20 Chainlink NAV feeds on Base Mainnet use a 0.5% deviation threshold + 24h heartbeat
                // (observed regular-hours intervals reach 2.25h on MSFTc/GOOGLc); align heartbeat to 86_400s.
                maxOracleHeartbeat: 86_400,
                minWitnessLiquidityUsd: 2_000_000e18
            })
        );

        (, int256 answer,,,) = IAggregatorV3(navFeed).latestRoundData();
        uint8 feedDec = IAggregatorV3(navFeed).decimals();
        require(answer > 0, "Invalid Base B20 NAV feed answer");
        uint256 navWad = uint256(answer) * (10 ** uint256(18 - feedDec));
        oracleAdapter.setAggregator(pid, navFeed, navWad);

        if (initPool) {
            // 6-dec USDC + 8-dec B20 Stock:
            //   if !isStock0 (currency0 = USDC, currency1 = B20): ratio = 10^8 / (P * 10^6) = 100e18 / navWad
            //   if  isStock0 (currency0 = B20, currency1 = USDC): ratio = (P * 10^6) / 10^8 = navWad / 100e18
            uint256 ratioX192 = isStock0
                ? FullMath.mulDiv(navWad, uint256(1) << 192, 100e18)
                : FullMath.mulDiv(100e18, uint256(1) << 192, navWad);
            uint160 sqrtPriceX96 = uint160(_sqrt256(ratioX192));
            pm.initialize(key, sqrtPriceX96);
        }
    }

    function _logBaseB20Snapshot(
        string memory label,
        SessionAwarePricingHook hook,
        SessionLendingOracle lendingOracle,
        PoolKey memory key
    ) internal view {
        (SessionSnapshot memory snap, uint256 spotWad, uint256 fairWad,, uint24 buyFeePips, uint24 sellFeePips) =
            hook.previewSessionState(key);
        (uint256 borrowWad,) = lendingOracle.quoteRWAValuation(key.toId(), ActionClass.BORROW, true);
        console2.log(string.concat("  [", label, "] state / spotWad / fairWad / borrowWad / buyFeePips / sellFeePips:"));
        console2.log("    state:     ", uint256(snap.state));
        console2.log("    spotWad:   ", spotWad);
        console2.log("    fairWad:   ", fairWad);
        console2.log("    borrowWad: ", borrowWad);
        console2.log("    buy/sell:  ", buyFeePips, sellFeePips);
    }

    function _sqrt256(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;
        uint256 y = x;
        z = 1;
        if (y >= 0x100000000000000000000000000000000) {
            y >>= 128;
            z <<= 64;
        }
        if (y >= 0x10000000000000000) {
            y >>= 64;
            z <<= 32;
        }
        if (y >= 0x100000000) {
            y >>= 32;
            z <<= 16;
        }
        if (y >= 0x10000) {
            y >>= 16;
            z <<= 8;
        }
        if (y >= 0x100) {
            y >>= 8;
            z <<= 4;
        }
        if (y >= 0x10) {
            y >>= 4;
            z <<= 2;
        }
        if (y >= 0x8) {
            z <<= 1;
        }
        for (uint256 i = 0; i < 7; i++) {
            z = (z + x / z) >> 1;
        }
        uint256 z1 = x / z;
        return z < z1 ? z : z1;
    }

    function _mineSalt(address deployer, bytes32 initCodeHash)
        internal
        pure
        returns (bytes32 salt, address hookAddr)
    {
        for (uint256 i = 0; i < 300_000; i++) {
            salt = bytes32(i);
            hookAddr = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash))))
            );
            if ((uint160(hookAddr) & Hooks.ALL_HOOK_MASK) == REQUIRED_HOOK_FLAGS) {
                return (salt, hookAddr);
            }
        }
        revert("HookMiner: failed to find salt within 300k iterations");
    }

    function _nyse2026Low() internal pure returns (uint256) {
        return (uint256(1) << 0) | (uint256(1) << 18) | (uint256(1) << 46) | (uint256(1) << 92) | (uint256(1) << 144)
            | (uint256(1) << 169) | (uint256(1) << 183) | (uint256(1) << 249);
    }

    function _nyse2026High() internal pure returns (uint256) {
        return (uint256(1) << (329 - 256)) | (uint256(1) << (358 - 256));
    }

    function _nyse2026EarlyHigh() internal pure returns (uint256) {
        return (uint256(1) << (330 - 256)) | (uint256(1) << (357 - 256));
    }

    function _nyse2027Low() internal pure returns (uint256) {
        return (uint256(1) << 0) | (uint256(1) << 17) | (uint256(1) << 45) | (uint256(1) << 84) | (uint256(1) << 150)
            | (uint256(1) << 168) | (uint256(1) << 185) | (uint256(1) << 248);
    }

    function _nyse2027High() internal pure returns (uint256) {
        return (uint256(1) << (328 - 256)) | (uint256(1) << (357 - 256));
    }

    function _nyse2027EarlyHigh() internal pure returns (uint256) {
        return (uint256(1) << (329 - 256));
    }
}
