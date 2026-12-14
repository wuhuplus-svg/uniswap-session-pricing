// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {ISessionTypes} from "./interfaces/ISessionTypes.sol";
import {SessionOracleAdapter} from "./oracle/SessionOracleAdapter.sol";

/// @title TimelockedPolicyRegistry
/// @notice Audited V3.1 Zero-Custody Governance Registry enforcing "No Silent Mid-Crisis Rule Changes" (#26297 Post #9):
///         - Remediates M-01 & LOW-02:
///           1. `setOracleAdapter` is strict set-once (`OracleAdapterAlreadyConfigured`) to prevent atomic gate bypasses.
///           2. Immutable token metadata (`isStockCurrency0`, `stockDecimals`, `quoteDecimals`) cannot be mutated post-init.
///           3. `_isRelaxation(cur, next)` checks ALL 12 risk-relaxing fields dynamically at both queue and execute time.
contract TimelockedPolicyRegistry is ISessionTypes {
    uint256 public constant MIN_TIMELOCK_DELAY = 96 hours;
    uint16 public constant MAX_HAIRCUT_BPS = 5000;
    uint24 public constant MAX_V4_FEE_PIPS = 999_900;
    uint32 public constant MIN_SLOPE_K_MILLIS = 100;
    uint32 public constant MAX_SLOPE_K_MILLIS = 10_000;
    uint128 public constant MIN_WITNESS_TVL_FLOOR_USD = 100_000e18;

    struct QueuedPolicy {
        SessionPolicy policy;
        uint40 eta;
        bool isRelaxation;
        bool exists;
    }

    address public owner;
    address public pendingOwner;
    address public guardian;
    uint256 public timelockDelay;
    SessionOracleAdapter public oracleAdapter;

    mapping(PoolId => SessionPolicy) internal _policies;
    mapping(PoolId => QueuedPolicy) public queuedPolicies;
    mapping(PoolId => uint64) public policyEpoch;
    mapping(PoolId => bool) public isParamRatcheted;
    mapping(PoolId => bool) public isPoolPaused;

    error Unauthorized();
    error InvalidAddress();
    error InvalidDelay();
    error InvalidPolicyParameters();
    error ImmutableTokenMetadataMismatch();
    error OracleAdapterAlreadyConfigured();
    error OracleAdapterRequired();
    error PolicyAlreadyInitialized();
    error PolicyNotQueued();
    error PoolCurrentlyPaused();
    error RelaxationRequiresRegularOpenSession();
    error TimelockNotExpired(uint40 eta, uint40 currentTimestamp);
    error EmergencyRatchetCannotRelaxRisk();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event OracleAdapterConfigured(address indexed oracleAdapter);
    event PolicyInitialized(PoolId indexed poolId, uint64 epoch, SessionPolicy policy);
    event PolicyUpdateQueued(
        PoolId indexed poolId, uint64 nextEpoch, uint40 eta, bool isRelaxation, SessionPolicy proposed
    );
    event PolicyUpdateCancelled(PoolId indexed poolId);
    event PolicyUpdateExecuted(PoolId indexed poolId, uint64 epoch, SessionPolicy policy);
    event EmergencyTightenTriggered(
        PoolId indexed poolId,
        uint64 epoch,
        uint24 newMaxSurgeFeePips,
        uint32 newSlopeKMillis,
        uint16 newLendingHaircutBps,
        bool paused
    );
    event EmergencyPauseCleared(PoolId indexed poolId, uint64 epoch);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyGuardianOrOwner() {
        if (msg.sender != guardian && msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(address _owner, address _guardian, uint256 _timelockDelay) {
        if (_owner == address(0) || _guardian == address(0)) revert InvalidAddress();
        if (_timelockDelay < MIN_TIMELOCK_DELAY) revert InvalidDelay();
        owner = _owner;
        guardian = _guardian;
        timelockDelay = _timelockDelay;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        address old = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(old, owner);
    }

    function setGuardian(address newGuardian) external onlyOwner {
        if (newGuardian == address(0)) revert InvalidAddress();
        emit GuardianUpdated(guardian, newGuardian);
        guardian = newGuardian;
    }

    /// @notice Strict one-time binding to `SessionOracleAdapter` (prevents M-01 atomic adapter-swap gate bypass)
    function setOracleAdapter(SessionOracleAdapter _oracleAdapter) external onlyOwner {
        if (address(_oracleAdapter) == address(0)) revert InvalidAddress();
        if (address(oracleAdapter) != address(0)) revert OracleAdapterAlreadyConfigured();
        oracleAdapter = _oracleAdapter;
        emit OracleAdapterConfigured(address(_oracleAdapter));
    }

    function isEmergencyOverride(PoolId poolId) public view returns (bool) {
        return isParamRatcheted[poolId] || isPoolPaused[poolId];
    }

    function initializePolicy(PoolId poolId, SessionPolicy calldata policy) external onlyOwner {
        if (_policies[poolId].enabled) revert PolicyAlreadyInitialized();
        _validatePolicy(policy);

        _policies[poolId] = policy;
        policyEpoch[poolId] = 1;
        emit PolicyInitialized(poolId, 1, policy);
    }

    function queuePolicyUpdate(PoolId poolId, SessionPolicy calldata newPolicy)
        external
        onlyOwner
        returns (uint40 eta)
    {
        _validatePolicy(newPolicy);
        SessionPolicy memory cur = _policies[poolId];
        if (cur.enabled) {
            if (
                newPolicy.isStockCurrency0 != cur.isStockCurrency0 || newPolicy.stockDecimals != cur.stockDecimals
                    || newPolicy.quoteDecimals != cur.quoteDecimals
            ) {
                revert ImmutableTokenMetadataMismatch();
            }
        }

        bool relaxes = _isRelaxation(cur, newPolicy);
        eta = uint40(block.timestamp + timelockDelay);
        queuedPolicies[poolId] = QueuedPolicy({policy: newPolicy, eta: eta, isRelaxation: relaxes, exists: true});
        emit PolicyUpdateQueued(poolId, policyEpoch[poolId] + 1, eta, relaxes, newPolicy);
    }

    function cancelPolicyUpdate(PoolId poolId) external onlyGuardianOrOwner {
        if (!queuedPolicies[poolId].exists) revert PolicyNotQueued();
        delete queuedPolicies[poolId];
        emit PolicyUpdateCancelled(poolId);
    }

    function executePolicyUpdate(PoolId poolId) external onlyOwner {
        QueuedPolicy memory queued = queuedPolicies[poolId];
        if (!queued.exists) revert PolicyNotQueued();
        if (isPoolPaused[poolId]) revert PoolCurrentlyPaused();
        if (block.timestamp < queued.eta) {
            revert TimelockNotExpired(queued.eta, uint40(block.timestamp));
        }

        SessionPolicy memory cur = _policies[poolId];
        bool relaxesNow = queued.isRelaxation || _isRelaxation(cur, queued.policy);
        if (relaxesNow) {
            if (address(oracleAdapter) == address(0)) revert OracleAdapterRequired();
            SessionPolicy memory evalPol = cur.enabled ? cur : queued.policy;
            SessionSnapshot memory snap = oracleAdapter.evaluateSession(poolId, evalPol, 0);
            if (snap.state != SessionState.REGULAR_OPEN && snap.state != SessionState.REOPEN_DECAY) {
                revert RelaxationRequiresRegularOpenSession();
            }
        }

        delete queuedPolicies[poolId];
        _policies[poolId] = queued.policy;
        isParamRatcheted[poolId] = false;
        uint64 newEpoch = ++policyEpoch[poolId];
        emit PolicyUpdateExecuted(poolId, newEpoch, queued.policy);
    }

    function triggerEmergencyTighten(
        PoolId poolId,
        uint24 higherMaxSurgeFeePips,
        uint32 steeperSlopeKMillis,
        uint16 higherLendingHaircutBps,
        bool pausePool
    ) external onlyGuardianOrOwner {
        SessionPolicy storage current = _policies[poolId];
        if (!current.enabled) revert InvalidPolicyParameters();

        if (
            higherMaxSurgeFeePips < current.maxSurgeFeePips || higherMaxSurgeFeePips > MAX_V4_FEE_PIPS
                || steeperSlopeKMillis < current.slopeKMillis || steeperSlopeKMillis > MAX_SLOPE_K_MILLIS
                || higherLendingHaircutBps < current.lendingHaircutBps || higherLendingHaircutBps > MAX_HAIRCUT_BPS
        ) {
            revert EmergencyRatchetCannotRelaxRisk();
        }

        bool alteredParams = higherMaxSurgeFeePips > current.maxSurgeFeePips
            || steeperSlopeKMillis > current.slopeKMillis || higherLendingHaircutBps > current.lendingHaircutBps;

        current.maxSurgeFeePips = higherMaxSurgeFeePips;
        current.slopeKMillis = steeperSlopeKMillis;
        current.lendingHaircutBps = higherLendingHaircutBps;

        if (alteredParams) {
            isParamRatcheted[poolId] = true;
        }
        isPoolPaused[poolId] = pausePool;

        QueuedPolicy memory q = queuedPolicies[poolId];
        if (q.exists && _isRelaxation(current, q.policy)) {
            delete queuedPolicies[poolId];
            emit PolicyUpdateCancelled(poolId);
        }

        uint64 newEpoch = ++policyEpoch[poolId];
        emit EmergencyTightenTriggered(
            poolId, newEpoch, higherMaxSurgeFeePips, steeperSlopeKMillis, higherLendingHaircutBps, pausePool
        );
    }

    function clearEmergencyPause(PoolId poolId) external onlyOwner {
        isPoolPaused[poolId] = false;
        uint64 newEpoch = ++policyEpoch[poolId];
        emit EmergencyPauseCleared(poolId, newEpoch);
    }

    function getPolicy(PoolId poolId) external view returns (SessionPolicy memory) {
        return _policies[poolId];
    }

    function _isRelaxation(SessionPolicy memory cur, SessionPolicy memory next) internal pure returns (bool) {
        if (!cur.enabled) return true;
        return next.minFeePips < cur.minFeePips || next.normalFeePips < cur.normalFeePips
            || next.maxSurgeFeePips < cur.maxSurgeFeePips || next.reopenMaxFeePips < cur.reopenMaxFeePips
            || next.reopenDecaySeconds < cur.reopenDecaySeconds
            || next.sectorDriftGammaPips < cur.sectorDriftGammaPips || next.driftScaleBps > cur.driftScaleBps
            || next.slopeKMillis < cur.slopeKMillis || next.lendingHaircutBps < cur.lendingHaircutBps
            || next.maxOracleHeartbeat > cur.maxOracleHeartbeat
            || (next.minWitnessLiquidityUsd != 0 && next.minWitnessLiquidityUsd < cur.minWitnessLiquidityUsd)
            || (cur.minWitnessLiquidityUsd == 0 && next.minWitnessLiquidityUsd != 0)
            || next.sectorId != cur.sectorId;
    }

    function _validatePolicy(SessionPolicy calldata p) internal pure {
        if (!p.enabled) revert InvalidPolicyParameters();
        if (p.stockDecimals > 18 || p.quoteDecimals > 18) revert InvalidPolicyParameters();
        if (p.lendingHaircutBps == 0 || p.lendingHaircutBps > MAX_HAIRCUT_BPS) revert InvalidPolicyParameters();
        if (p.maxOracleHeartbeat == 0) revert InvalidPolicyParameters();
        if (p.minFeePips == 0 || p.normalFeePips <= p.minFeePips || p.maxSurgeFeePips <= p.normalFeePips) {
            revert InvalidPolicyParameters();
        }
        if (p.maxSurgeFeePips > MAX_V4_FEE_PIPS || p.reopenMaxFeePips > MAX_V4_FEE_PIPS) {
            revert InvalidPolicyParameters();
        }
        if (p.reopenMaxFeePips < p.normalFeePips) revert InvalidPolicyParameters();
        if (p.sectorDriftGammaPips > 200_000) revert InvalidPolicyParameters();
        if (p.slopeKMillis < MIN_SLOPE_K_MILLIS || p.slopeKMillis > MAX_SLOPE_K_MILLIS) {
            revert InvalidPolicyParameters();
        }
        if (p.sectorDriftGammaPips > 0 && p.driftScaleBps == 0) revert InvalidPolicyParameters();
        if (p.minWitnessLiquidityUsd != 0 && p.minWitnessLiquidityUsd < MIN_WITNESS_TVL_FLOOR_USD) {
            revert InvalidPolicyParameters();
        }
    }
}
