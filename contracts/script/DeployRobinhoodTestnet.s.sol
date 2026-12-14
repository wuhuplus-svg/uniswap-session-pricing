// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";

import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../src/oracle/SessionOracleAdapter.sol";
import {SectorCorrelationRegistry} from "../src/oracle/SectorCorrelationRegistry.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title DeployRobinhoodTestnet
/// @notice Mines valid Uniswap v4 zero-custody Hook flag bits (`0x15C0`: afterInitialize | afterAddLiquidity |
///         afterRemoveLiquidity | beforeSwap | afterSwap) via CREATE2, configures 2026 & 2027 NYSE holiday bitmaps,
///         and deploys the Audited V3.1 Continuous Peer-Correlation Pricing suite.
contract DeployRobinhoodTestnet is Script {
    address constant DETERMINISTIC_CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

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
        address poolManagerAddr = vm.envAddress("POOL_MANAGER");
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
        bytes memory initCode = abi.encodePacked(type(SessionAwarePricingHook).creationCode, constructorArgs);
        bytes32 initCodeHash = keccak256(initCode);

        (bytes32 salt, address expectedHookAddr) = _mineSalt(DETERMINISTIC_CREATE2_FACTORY, initCodeHash);
        SessionAwarePricingHook hook =
            new SessionAwarePricingHook{salt: salt}(pm, registry, oracleAdapter, sectorRegistry, true);
        require(address(hook) == expectedHookAddr, "CREATE2 hook address mismatch");

        sectorRegistry.setAuthorizedHook(address(hook));

        // Note: 2-step transferOwnership requires `coldAdmin` to call `acceptOwnership()` on each contract
        if (coldAdmin != deployer) {
            registry.transferOwnership(coldAdmin);
            oracleAdapter.transferOwnership(coldAdmin);
            sectorRegistry.transferOwnership(coldAdmin);
        }

        vm.stopBroadcast();

        console2.log("Robinhood Chain V3.1 Zero-Custody Continuous Peer-Fee Deployment Complete:");
        console2.log("  TimelockedPolicyRegistry: ", address(registry));
        console2.log("  SessionOracleAdapter:     ", address(oracleAdapter));
        console2.log("  SectorCorrelationRegistry:", address(sectorRegistry));
        console2.log("  SessionAwarePricingHook:  ", address(hook));
        console2.log("  SessionLendingOracle:     ", address(lendingOracle));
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
