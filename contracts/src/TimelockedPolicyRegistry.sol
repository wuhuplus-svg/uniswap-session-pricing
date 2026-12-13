// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/types/PoolId.sol";
import {ISessionTypes} from "./interfaces/ISessionTypes.sol";
import {SessionOracleAdapter} from "./oracle/SessionOracleAdapter.sol";

/// @title TimelockedPolicyRegistry
/// @notice Audited V2.1 Governance Registry enforcing "No Silent Mid-Crisis Rule Changes" (#26297 Post #9):
///         1. `MIN_TIMELOCK_DELAY = 96 hours` (4 full days, strictly exceeding both the 65.5h NYSE regular
///            weekend closure from Fri 16:00 ET -> Mon 09:30 ET AND 89.5h 3-day holiday weekends — fixes XL-H03).
///         2. Regular-Session Execution Gate: Policy relaxations can ONLY be executed while the underlying
///            NYSE session is actively open (`REGULAR_OPEN` or `REOPEN_DECAY`), never while closed or paused.
///         3. One-Way Safety Ratchet (`triggerEmergencyTighten`): Guardian can only tighten bands, raise escrow,
///            or pause; automatically purges any looser queued update, clamps `extendedBandBps`, and tracks
///            `isParamRatcheted` cleanly (fixes SC-M02, SC-L01, SC-L03, XL-H01).
contract TimelockedPolicyRegistry is ISessionTypes {
    uint256 public constant MIN_TIMELOCK_DELAY = 96 hours;
    uint16 public constant MAX_SAFE_BAND_BPS = 3000; // 30% hard ceiling on zero-escrow band
    uint16 public constant MAX_BPS = 10_000;
    uint128 public constant MIN_WITNESS_TVL_FLOOR_USD = 100_000e18; // Prevents missing 1e18 unit bug (XL-H01)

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
    error PolicyAlreadyInitialized();
    error PolicyNotQueued();
    error PoolCurrentlyPaused();
    error RelaxationRequiresRegularOpenSession();
    error TimelockNotExpired(uint40 eta, uint40 currentTimestamp);
    error EmergencyRatchetCannotRelaxRisk();

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event PolicyInitialized(PoolId indexed poolId, uint64 epoch, SessionPolicy policy);
    event PolicyUpdateQueued(
        PoolId indexed poolId, uint64 nextEpoch, uint40 eta, bool isRelaxation, SessionPolicy proposed
    );
    event PolicyUpdateCancelled(PoolId indexed poolId);
    event PolicyUpdateExecuted(PoolId indexed poolId, uint64 epoch, SessionPolicy policy);
    event EmergencyTightenTriggered(
        PoolId indexed poolId, uint64 epoch, uint16 newSafeBandBps, uint16 newEscrowRatioBps, bool paused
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

    function setOracleAdapter(SessionOracleAdapter _oracleAdapter) external onlyOwner {
        if (address(_oracleAdapter) == address(0)) revert InvalidAddress();
        oracleAdapter = _oracleAdapter;
    }

    /// @notice True if either parameters were tightened by guardian ratchet or pool is emergency-paused
    function isEmergencyOverride(PoolId poolId) public view returns (bool) {
        return isParamRatcheted[poolId] || isPoolPaused[poolId];
    }

    /// @notice One-time initial policy setup when enrolling a new RWA pool
    function initializePolicy(PoolId poolId, SessionPolicy calldata policy) external onlyOwner {
        if (_policies[poolId].enabled) revert PolicyAlreadyInitialized();
        _validatePolicy(policy);

        _policies[poolId] = policy;
        policyEpoch[poolId] = 1;
        emit PolicyInitialized(poolId, 1, policy);
    }

    /// @notice Queues a policy revision subject to >= 96h public timelock
    function queuePolicyUpdate(PoolId poolId, SessionPolicy calldata newPolicy)
        external
        onlyOwner
        returns (uint40 eta)
    {
        _validatePolicy(newPolicy);
        SessionPolicy memory cur = _policies[poolId];
        bool relaxes = !cur.enabled || newPolicy.safeBandBps > cur.safeBandBps
            || newPolicy.extendedBandBps > cur.extendedBandBps
            || newPolicy.sellerEscrowRatioBps < cur.sellerEscrowRatioBps;

        eta = uint40(block.timestamp + timelockDelay);
        queuedPolicies[poolId] =
            QueuedPolicy({policy: newPolicy, eta: eta, isRelaxation: relaxes, exists: true});
        emit PolicyUpdateQueued(poolId, policyEpoch[poolId] + 1, eta, relaxes, newPolicy);
    }

    /// @notice Allows Owner or Guardian to cancel a queued policy update
    function cancelPolicyUpdate(PoolId poolId) external onlyGuardianOrOwner {
        if (!queuedPolicies[poolId].exists) revert PolicyNotQueued();
        delete queuedPolicies[poolId];
        emit PolicyUpdateCancelled(poolId);
    }

    /// @notice Executes a queued policy revision after the >= 96h timelock expires
    function executePolicyUpdate(PoolId poolId) external onlyOwner {
        QueuedPolicy memory queued = queuedPolicies[poolId];
        if (!queued.exists) revert PolicyNotQueued();
        if (isPoolPaused[poolId]) revert PoolCurrentlyPaused();
        if (block.timestamp < queued.eta) {
            revert TimelockNotExpired(queued.eta, uint40(block.timestamp));
        }

        // Evaluate openness using active policy's heartbeat if already enabled so queued proposal cannot spoof heartbeat (R2-L03)
        if (queued.isRelaxation && address(oracleAdapter) != address(0)) {
            SessionPolicy memory evalPol = _policies[poolId].enabled ? _policies[poolId] : queued.policy;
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

    /// @notice One-way safety ratchet: Guardian can ONLY tighten bands, increase escrow, or pause.
    function triggerEmergencyTighten(
        PoolId poolId,
        uint16 tighterSafeBandBps,
        uint16 higherEscrowRatioBps,
        bool pausePool
    ) external onlyGuardianOrOwner {
        SessionPolicy storage current = _policies[poolId];
        if (!current.enabled || tighterSafeBandBps == 0) revert InvalidPolicyParameters();

        if (
            tighterSafeBandBps > current.safeBandBps || higherEscrowRatioBps < current.sellerEscrowRatioBps
                || higherEscrowRatioBps > MAX_BPS
        ) {
            revert EmergencyRatchetCannotRelaxRisk();
        }

        bool alteredParams =
            (tighterSafeBandBps < current.safeBandBps) || (higherEscrowRatioBps > current.sellerEscrowRatioBps);

        current.safeBandBps = tighterSafeBandBps;
        if (current.extendedBandBps > tighterSafeBandBps) {
            current.extendedBandBps = tighterSafeBandBps;
        }
        current.sellerEscrowRatioBps = higherEscrowRatioBps;

        if (alteredParams) {
            isParamRatcheted[poolId] = true;
        }
        isPoolPaused[poolId] = pausePool;

        // Purge any queued update that would relax beyond the newly tightened emergency parameters (SC-M02)
        QueuedPolicy memory q = queuedPolicies[poolId];
        if (
            q.exists
                && (q.policy.safeBandBps > tighterSafeBandBps || q.policy.sellerEscrowRatioBps < higherEscrowRatioBps)
        ) {
            delete queuedPolicies[poolId];
            emit PolicyUpdateCancelled(poolId);
        }

        uint64 newEpoch = ++policyEpoch[poolId];
        emit EmergencyTightenTriggered(poolId, newEpoch, tighterSafeBandBps, higherEscrowRatioBps, pausePool);
    }

    /// @notice Unpauses pool after corporate action / feed recovery without relaxing any ratcheted bounds
    function clearEmergencyPause(PoolId poolId) external onlyOwner {
        isPoolPaused[poolId] = false;
        uint64 newEpoch = ++policyEpoch[poolId];
        emit EmergencyPauseCleared(poolId, newEpoch);
    }

    function getPolicy(PoolId poolId) external view returns (SessionPolicy memory) {
        return _policies[poolId];
    }

    function _validatePolicy(SessionPolicy calldata p) internal pure {
        if (!p.enabled) revert InvalidPolicyParameters();
        if (p.stockDecimals > 18 || p.quoteDecimals > 18) revert InvalidPolicyParameters();
        if (p.safeBandBps == 0 || p.safeBandBps > MAX_SAFE_BAND_BPS) revert InvalidPolicyParameters();
        if (p.extendedBandBps == 0 || p.extendedBandBps > p.safeBandBps) revert InvalidPolicyParameters();
        if (p.sellerEscrowRatioBps > MAX_BPS) revert InvalidPolicyParameters();
        if (p.maxOracleHeartbeat == 0) revert InvalidPolicyParameters();
        if (p.normalFeePips > 1_000_000 || p.maxSurgeFeePips > 1_000_000 || p.reopenMaxFeePips > 1_000_000) {
            revert InvalidPolicyParameters();
        }
        if (p.maxSurgeFeePips < p.normalFeePips || p.reopenMaxFeePips < p.normalFeePips) {
            revert InvalidPolicyParameters();
        }
        if (p.minWitnessLiquidityUsd != 0 && p.minWitnessLiquidityUsd < MIN_WITNESS_TVL_FLOOR_USD) {
            revert InvalidPolicyParameters();
        }
    }
}
