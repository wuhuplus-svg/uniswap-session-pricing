// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";

import {TimelockedPolicyRegistry} from "../src/TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "../src/oracle/SessionOracleAdapter.sol";
import {EscrowSettlementVault} from "../src/EscrowSettlementVault.sol";
import {SessionAwarePricingHook} from "../src/SessionAwarePricingHook.sol";
import {SessionLendingOracle} from "../src/lending/SessionLendingOracle.sol";

/// @title DeployRobinhoodTestnet
/// @notice Mines valid Uniswap v4 Hook flag bits via CREATE2, configures separated cold/hot roles
///         (`ADMIN`, `GUARDIAN`, `ORACLE_FEEDER`), initializes 2026 & 2027 NYSE holiday bitmaps, and
///         deploys the full Session-Aware Pricing suite to Robinhood Chain Testnet (Chain ID 46630).
contract DeployRobinhoodTestnet is Script {
    address constant DETERMINISTIC_CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    uint160 constant REQUIRED_HOOK_FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function run() external {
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
        EscrowSettlementVault escrowVault = new EscrowSettlementVault(pm, deployer);
        SessionLendingOracle lendingOracle = new SessionLendingOracle(registry, oracleAdapter);

        registry.setOracleAdapter(oracleAdapter);

        // Pre-populate 2026 & 2027 standard NYSE holiday bitmaps (New Year, MLK, Presidents, Good Friday,
        // Memorial, Juneteenth, Independence, Labor, Thanksgiving, Christmas)
        oracleAdapter.setYearlyCalendarBitmaps(2026, _nyse2026Low(), _nyse2026High(), 0, _nyse2026EarlyHigh());
        oracleAdapter.setYearlyCalendarBitmaps(2027, _nyse2027Low(), _nyse2027High(), 0, _nyse2027EarlyHigh());

        bytes memory constructorArgs = abi.encode(pm, registry, oracleAdapter, escrowVault, true);
        bytes memory initCode = abi.encodePacked(type(SessionAwarePricingHook).creationCode, constructorArgs);
        bytes32 initCodeHash = keccak256(initCode);

        (bytes32 salt, address expectedHookAddr) = _mineSalt(DETERMINISTIC_CREATE2_FACTORY, initCodeHash);
        SessionAwarePricingHook hook =
            new SessionAwarePricingHook{salt: salt}(pm, registry, oracleAdapter, escrowVault, true);
        require(address(hook) == expectedHookAddr, "CREATE2 hook address mismatch");

        escrowVault.setAuthorizedHook(address(hook));
        oracleAdapter.setAuthorizedHook(address(hook));

        // Initiate 2-step ownership handoff to separated cold multisig if distinct from hot deployer
        if (coldAdmin != deployer) {
            registry.transferOwnership(coldAdmin);
            oracleAdapter.transferOwnership(coldAdmin);
            escrowVault.transferOwnership(coldAdmin);
        }

        vm.stopBroadcast();

        console2.log("Robinhood Chain V2.1 Deployment Complete:");
        console2.log("  TimelockedPolicyRegistry:", address(registry));
        console2.log("  SessionOracleAdapter:    ", address(oracleAdapter));
        console2.log("  EscrowSettlementVault:   ", address(escrowVault));
        console2.log("  SessionAwarePricingHook: ", address(hook));
        console2.log("  SessionLendingOracle:    ", address(lendingOracle));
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

    // 2026 NYSE holidays (0-indexed day-of-year): Jan 1 (0), Jan 19 (18), Feb 16 (46), Apr 3 (92),
    // May 25 (144), Jun 19 (169), Jul 3 (183) | Sep 7 (249) -> low; Nov 26 (329->73), Dec 25 (358->102) -> high
    function _nyse2026Low() internal pure returns (uint256) {
        return (uint256(1) << 0) | (uint256(1) << 18) | (uint256(1) << 46) | (uint256(1) << 92) | (uint256(1) << 144)
            | (uint256(1) << 169) | (uint256(1) << 183) | (uint256(1) << 249);
    }

    function _nyse2026High() internal pure returns (uint256) {
        return (uint256(1) << (329 - 256)) | (uint256(1) << (358 - 256));
    }

    function _nyse2026EarlyHigh() internal pure returns (uint256) {
        // Nov 27 (330) & Dec 24 (357)
        return (uint256(1) << (330 - 256)) | (uint256(1) << (357 - 256));
    }

    // 2027 NYSE holidays: Jan 1 (0), Jan 18 (17), Feb 15 (45), Mar 26 (84), May 31 (150),
    // Jun 18 (168), Jul 5 (185), Sep 6 (248) -> low; Nov 25 (328->72), Dec 24 (357->101) -> high
    function _nyse2027Low() internal pure returns (uint256) {
        return (uint256(1) << 0) | (uint256(1) << 17) | (uint256(1) << 45) | (uint256(1) << 84) | (uint256(1) << 150)
            | (uint256(1) << 168) | (uint256(1) << 185) | (uint256(1) << 248);
    }

    function _nyse2027High() internal pure returns (uint256) {
        return (uint256(1) << (328 - 256)) | (uint256(1) << (357 - 256));
    }

    function _nyse2027EarlyHigh() internal pure returns (uint256) {
        // Nov 26 (329)
        return (uint256(1) << (329 - 256));
    }
}
