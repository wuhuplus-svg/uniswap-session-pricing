// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolId} from "v4-core/types/PoolId.sol";

import {ISessionTypes} from "../interfaces/ISessionTypes.sol";
import {ContinuousCurveMath} from "../libraries/ContinuousCurveMath.sol";
import {SessionPriceMath} from "../libraries/SessionPriceMath.sol";
import {TimelockedPolicyRegistry} from "../TimelockedPolicyRegistry.sol";
import {SessionOracleAdapter} from "./SessionOracleAdapter.sol";

/// @title SectorCorrelationRegistry
/// @notice Audited V3.1 Cross-Sectional US-Equity Peer Basket Registry & Flash-Loan-Proof 2-Factor
///         Woodbury-Kalman Return Predictor (#26297 Standard).
/// @dev Security remediations:
///      - C-02: Exposes `commitPostLiquidityDepth` (invoked on `afterAddLiquidity` & `afterRemoveLiquidity`),
///        immediately ratcheting down `packedEmaDepths` on LP withdrawal and using `min(lastSpotDepth, liveEmaDepth)`
///        so flash-LP + 1-wei swap phantom depth latching is impossible.
///      - CRITICAL-01 / H-01 / L-02: Keys each member's off-hours return checkpoint individually to its
///        verified `lastRegularCloseAt` (`uint32` timestamp, valid until year 2106) so midnight rollovers,
///        `09:30:00 ET` `REOPEN_AWAITING_FEED`, unconfigured holidays, and per-pool overrides never wipe live peer EMAs.
///      - HIGH-01 / MEDIUM-02 / L-01: Enforces `factor1LoadingWad > 0` (sector coherence), `idioVarWad >= 1e12`,
///        `totalVarWad >= idioVarWad`, and `(b1^2 + b2^2)/1e18 <= totalVarWad * 2` (mathematically overflow-free).
///      - M-06: Set-once `setAuthorizedHook`, `guardian` cancellation, regular-open session gate on
///        `executeSectorUpdate`, and preservation of existing member EMAs across basket updates.
///      - I-03: Packed `uint32` Unix timestamps are valid through `2106-02-07 06:28:15 UTC`.
contract SectorCorrelationRegistry is ISessionTypes {
    using StateLibrary for IPoolManager;

    uint256 public constant MAX_SECTOR_MEMBERS = 8;
    uint256 public constant MIN_TIMELOCK_DELAY = 96 hours;
    uint256 public constant EMA_TAU_SECONDS = 15 minutes;
    uint256 internal constant WAD = 1e18;
    int256 internal constant IWAD = 1e18;
    int256 internal constant MAX_CLAMP_LOG_MICRO = 20_000_000; // +-20.0 natural log units in 1e-6 micro-log
    uint256 internal constant DEPTH_UNIT_WAD = 100e18; // $100 USD per uint32 unit (up to $429.4B per pool)

    struct SectorConfig {
        bool initialized;
        uint8 memberCount;
        uint128 depthRefL0UsdWad;
        uint64 kappaWad;
        uint256 packedEmaReturns;       // 8 x int32 log-returns in 1e-6 micro units
        uint256 packedLastSpotReturns;  // 8 x int32 latest committed spot log-returns in 1e-6 micro units
        uint256 packedReturnUpdated;    // 8 x uint32 Unix timestamps for off-hours return checkpoints
        uint256 packedReturnCloseTs;    // 8 x uint32 `lastRegularCloseAt` anchor per member (fixes CRITICAL-01 / L-02)
        uint256 packedEmaDepths;        // 8 x uint32 active virtual pool TVL in $100 units
        uint256 packedLastSpotDepths;   // 8 x uint32 latest committed active TVL in $100 units
        uint256 packedDepthUpdated;     // 8 x uint32 Unix timestamps for depth checkpoints
    }

    struct QueuedSectorUpdate {
        bool exists;
        uint40 eta;
        uint128 depthRefL0UsdWad;
        uint64 kappaWad;
        SectorMemberParams[] members;
    }

    IPoolManager public immutable poolManager;
    TimelockedPolicyRegistry public immutable policyRegistry;
    SessionOracleAdapter public immutable oracleAdapter;

    address public owner;
    address public pendingOwner;
    address public authorizedHook;
    uint256 public timelockDelay;

    mapping(bytes32 => SectorConfig) public sectors;
    mapping(bytes32 => SectorMemberParams[8]) internal _sectorMembers;
    mapping(bytes32 => mapping(PoolId => uint8)) public memberIndexPlusOne;
    mapping(bytes32 => QueuedSectorUpdate) internal _queuedUpdates;

    error Unauthorized();
    error InvalidAddress();
    error InvalidDelay();
    error InvalidSectorParameters();
    error HookAlreadyConfigured();
    error SectorAlreadyInitialized();
    error SectorNotInitialized();
    error SectorUpdateNotQueued();
    error SectorUpdateRequiresRegularOpenSession();
    error TimelockNotExpired(uint40 eta, uint40 currentTimestamp);

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event AuthorizedHookConfigured(address indexed hook);
    event SectorInitialized(bytes32 indexed sectorId, uint8 memberCount, uint128 depthRefL0UsdWad, uint64 kappaWad);
    event SectorUpdateQueued(bytes32 indexed sectorId, uint40 eta, uint8 memberCount);
    event SectorUpdateCancelled(bytes32 indexed sectorId);
    event SectorUpdateExecuted(bytes32 indexed sectorId, uint8 memberCount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyGuardianOrOwner() {
        if (msg.sender != owner && msg.sender != policyRegistry.guardian()) revert Unauthorized();
        _;
    }

    modifier onlyHook() {
        if (msg.sender != authorizedHook) revert Unauthorized();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        TimelockedPolicyRegistry _policyRegistry,
        SessionOracleAdapter _oracleAdapter,
        address _owner,
        uint256 _timelockDelay
    ) {
        if (
            address(_poolManager) == address(0) || address(_policyRegistry) == address(0)
                || address(_oracleAdapter) == address(0) || _owner == address(0)
        ) {
            revert InvalidAddress();
        }
        if (_timelockDelay < MIN_TIMELOCK_DELAY) revert InvalidDelay();
        poolManager = _poolManager;
        policyRegistry = _policyRegistry;
        oracleAdapter = _oracleAdapter;
        owner = _owner;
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

    /// @notice Strict one-time binding to `SessionAwarePricingHook` (prevents M-06 arbitrary observation injection)
    function setAuthorizedHook(address _hook) external onlyOwner {
        if (_hook == address(0)) revert InvalidAddress();
        if (authorizedHook != address(0)) revert HookAlreadyConfigured();
        authorizedHook = _hook;
        emit AuthorizedHookConfigured(_hook);
    }

    function initializeSector(
        bytes32 sectorId,
        uint128 depthRefL0UsdWad,
        uint64 kappaWad,
        SectorMemberParams[] calldata members
    ) external onlyOwner {
        if (sectors[sectorId].initialized) revert SectorAlreadyInitialized();
        _validateSector(sectorId, depthRefL0UsdWad, kappaWad, members);
        _applySectorConfig(sectorId, depthRefL0UsdWad, kappaWad, members, false);
        emit SectorInitialized(sectorId, uint8(members.length), depthRefL0UsdWad, kappaWad);
    }

    function queueSectorUpdate(
        bytes32 sectorId,
        uint128 depthRefL0UsdWad,
        uint64 kappaWad,
        SectorMemberParams[] calldata members
    ) external onlyOwner returns (uint40 eta) {
        if (!sectors[sectorId].initialized) revert SectorNotInitialized();
        _validateSector(sectorId, depthRefL0UsdWad, kappaWad, members);

        eta = uint40(block.timestamp + timelockDelay);
        QueuedSectorUpdate storage q = _queuedUpdates[sectorId];
        q.exists = true;
        q.eta = eta;
        q.depthRefL0UsdWad = depthRefL0UsdWad;
        q.kappaWad = kappaWad;
        delete q.members;
        for (uint256 i = 0; i < members.length; i++) {
            q.members.push(members[i]);
        }
        emit SectorUpdateQueued(sectorId, eta, uint8(members.length));
    }

    function cancelSectorUpdate(bytes32 sectorId) external onlyGuardianOrOwner {
        if (!_queuedUpdates[sectorId].exists) revert SectorUpdateNotQueued();
        delete _queuedUpdates[sectorId];
        emit SectorUpdateCancelled(sectorId);
    }

    function executeSectorUpdate(bytes32 sectorId) external onlyOwner {
        QueuedSectorUpdate storage q = _queuedUpdates[sectorId];
        if (!q.exists) revert SectorUpdateNotQueued();
        if (block.timestamp < q.eta) revert TimelockNotExpired(q.eta, uint40(block.timestamp));

        // Require NYSE regular open session across ALL active basket members so updates never wipe off-hours EMAs mid-weekend (M-06 & R2-L-01)
        uint256 curCount = sectors[sectorId].memberCount;
        uint256 enabledChecked = 0;
        for (uint256 i = 0; i < curCount; i++) {
            PoolId memberPid = _sectorMembers[sectorId][i].poolId;
            SessionPolicy memory pol = policyRegistry.getPolicy(memberPid);
            if (pol.enabled) {
                enabledChecked++;
                SessionSnapshot memory snap = oracleAdapter.evaluateSession(memberPid, pol, 0);
                if (snap.state != SessionState.REGULAR_OPEN && snap.state != SessionState.REOPEN_DECAY) {
                    revert SectorUpdateRequiresRegularOpenSession();
                }
            }
        }
        for (uint256 i = 0; i < q.members.length; i++) {
            PoolId nextPid = q.members[i].poolId;
            SessionPolicy memory nextPol = policyRegistry.getPolicy(nextPid);
            if (nextPol.enabled) {
                enabledChecked++;
                SessionSnapshot memory nextSnap = oracleAdapter.evaluateSession(nextPid, nextPol, 0);
                if (nextSnap.state != SessionState.REGULAR_OPEN && nextSnap.state != SessionState.REOPEN_DECAY) {
                    revert SectorUpdateRequiresRegularOpenSession();
                }
            }
        }
        if (enabledChecked == 0) revert SectorUpdateRequiresRegularOpenSession();

        SectorMemberParams[] memory nextMembers = q.members;
        uint128 nextL0 = q.depthRefL0UsdWad;
        uint64 nextKappa = q.kappaWad;
        delete _queuedUpdates[sectorId];

        _applySectorConfig(sectorId, nextL0, nextKappa, nextMembers, true);
        emit SectorUpdateExecuted(sectorId, uint8(nextMembers.length));
    }

    function getSectorMember(bytes32 sectorId, uint256 index) external view returns (SectorMemberParams memory) {
        return _sectorMembers[sectorId][index];
    }

    /// @notice Invoked by `afterAddLiquidity` and `afterRemoveLiquidity` to synchronize end-of-tx active depth (fixes C-02 & R2-M-01)
    function commitPostLiquidityDepth(
        bytes32 sectorId,
        PoolId poolId,
        uint256 postActiveTvlUsdWad,
        uint256 netRealRemovedUsdWad
    ) external onlyHook {
        if (sectorId == bytes32(0)) return;
        SectorConfig storage cfg = sectors[sectorId];
        if (!cfg.initialized) return;
        uint8 idxPlusOne = memberIndexPlusOne[sectorId][poolId];
        if (idxPlusOne == 0) return;
        _updateMemberDepth(cfg, uint256(idxPlusOne - 1), postActiveTvlUsdWad, netRealRemovedUsdWad);
    }

    /// @notice Invoked by `SessionAwarePricingHook.afterSwap`
    function commitPostSwapObservation(
        bytes32 sectorId,
        PoolId poolId,
        uint40 lastRegularCloseAt,
        bool isOffHours,
        int256 postLogReturnWad,
        uint256 postActiveTvlUsdWad
    ) external onlyHook {
        if (sectorId == bytes32(0)) return;
        SectorConfig storage cfg = sectors[sectorId];
        if (!cfg.initialized) return;
        uint8 idxPlusOne = memberIndexPlusOne[sectorId][poolId];
        if (idxPlusOne == 0) return;
        uint256 idx = uint256(idxPlusOne - 1);

        // 1. Update cross-session depth EMA without downward swap ratchet so temporary tick excursions cannot zero peer depth (fixes R2-M-01)
        _updateMemberDepth(cfg, idx, postActiveTvlUsdWad, 0);

        // 2. Per-member off-hours return checkpoint keyed to `uint32(lastRegularCloseAt)` (fixes CRITICAL-01 / L-02)
        if (!isOffHours) {
            cfg.packedEmaReturns = _packInt32(cfg.packedEmaReturns, idx, 0);
            cfg.packedLastSpotReturns = _packInt32(cfg.packedLastSpotReturns, idx, 0);
            cfg.packedReturnUpdated = _packUint32(cfg.packedReturnUpdated, idx, 0);
            cfg.packedReturnCloseTs = _packUint32(cfg.packedReturnCloseTs, idx, uint32(lastRegularCloseAt));
            return;
        }

        uint32 closeTs32 = uint32(lastRegularCloseAt);
        uint32 prevCloseTs32 = _unpackUint32(cfg.packedReturnCloseTs, idx);
        uint32 prevRetUpdated = _unpackUint32(cfg.packedReturnUpdated, idx);

        int32 curEmaRet;
        if (prevRetUpdated == 0 || prevCloseTs32 != closeTs32) {
            curEmaRet = 0;
            cfg.packedReturnCloseTs = _packUint32(cfg.packedReturnCloseTs, idx, closeTs32);
        } else {
            curEmaRet = _liveEmaInt32(
                _unpackInt32(cfg.packedEmaReturns, idx),
                _unpackInt32(cfg.packedLastSpotReturns, idx),
                prevRetUpdated
            );
        }

        int32 newSpotMicro = _toLogMicro(postLogReturnWad);
        cfg.packedEmaReturns = _packInt32(cfg.packedEmaReturns, idx, curEmaRet);
        cfg.packedLastSpotReturns = _packInt32(cfg.packedLastSpotReturns, idx, newSpotMicro);
        cfg.packedReturnUpdated = _packUint32(cfg.packedReturnUpdated, idx, uint32(block.timestamp));
    }

    /// @notice Evaluates the 2-factor Woodbury-Kalman Bayesian conditional return forecast for `poolId`
    function evaluatePeerPrediction(
        bytes32 sectorId,
        PoolId poolId,
        uint40 targetLastRegularCloseAt,
        uint16 fallbackSigmaBps,
        int256 rPreWad,
        int256 rPostWad
    )
        public
        view
        returns (
            int256 hatPreWad,
            int256 hatPostWad,
            int256 peerOnlyHatWad,
            uint256 sigmaScaleWad
        )
    {
        uint256 fallbackSigma = uint256(fallbackSigmaBps > 0 ? fallbackSigmaBps : 500) * 1e14;
        if (sectorId == bytes32(0)) {
            return (0, 0, 0, fallbackSigma);
        }

        SectorConfig storage cfg = sectors[sectorId];
        uint8 idxPlusOne = memberIndexPlusOne[sectorId][poolId];
        if (!cfg.initialized || idxPlusOne == 0) {
            return (0, 0, 0, fallbackSigma);
        }

        uint256 targetIdx = uint256(idxPlusOne - 1);
        uint256 count = cfg.memberCount;

        uint256 pEmaRet = cfg.packedEmaReturns;
        uint256 pSpotRet = cfg.packedLastSpotReturns;
        uint256 pRetUpd = cfg.packedReturnUpdated;
        uint256 pCloseTs = cfg.packedReturnCloseTs;
        uint256 pEmaDep = cfg.packedEmaDepths;
        uint256 pSpotDep = cfg.packedLastSpotDepths;
        uint256 pDepUpd = cfg.packedDepthUpdated;

        uint256 L0 = uint256(cfg.depthRefL0UsdWad);
        int256 kappa = int256(uint256(cfg.kappaWad));

        int256 m11Peers = IWAD;
        int256 m12Peers = 0;
        int256 m22Peers = IWAD;
        int256 rhs1Peers = 0;
        int256 rhs2Peers = 0;

        for (uint256 j = 0; j < count; j++) {
            if (j == targetIdx) continue;
            SectorMemberParams memory mj = _sectorMembers[sectorId][j];

            uint256 depthUsdWad = _effectiveMemberDepthUsdWad(pEmaDep, pSpotDep, pDepUpd, j);
            if (depthUsdWad == 0) continue;

            uint256 wtWad = FullMath.mulDiv(uint256(mj.advWeightWad), depthUsdWad, depthUsdWad + L0);
            if (wtWad == 0) continue;

            int256 iWt = int256(wtWad);
            int256 b1 = int256(mj.factor1LoadingWad);
            int256 b2 = int256(mj.factor2LoadingWad);
            int256 denomWad2 = iWt * int256(uint256(mj.idioVarWad)) + kappa * int256(uint256(mj.totalVarWad));

            m11Peers += (iWt * b1 * b1) / denomWad2;
            m12Peers += (iWt * b1 * b2) / denomWad2;
            m22Peers += (iWt * b2 * b2) / denomWad2;

            uint32 rUpd = _unpackUint32(pRetUpd, j);
            if (rUpd != 0 && _isPeerReturnSameClosure(mj.poolId, _unpackUint32(pCloseTs, j), targetLastRegularCloseAt)) {
                int32 emaMicro = _liveEmaInt32(_unpackInt32(pEmaRet, j), _unpackInt32(pSpotRet, j), rUpd);
                int256 rPeerWad = int256(emaMicro) * 1e12;
                rhs1Peers += (iWt * b1 * rPeerWad) / denomWad2;
                rhs2Peers += (iWt * b2 * rPeerWad) / denomWad2;
            }
        }

        SectorMemberParams memory mi = _sectorMembers[sectorId][targetIdx];
        sigmaScaleWad = uint256(mi.residScaleSigmaWad);
        int256 bi1 = int256(mi.factor1LoadingWad);
        int256 bi2 = int256(mi.factor2LoadingWad);

        peerOnlyHatWad = _solve2x2AndProject(m11Peers, m12Peers, m22Peers, rhs1Peers, rhs2Peers, bi1, bi2);

        uint256 selfDepthUsdWad = _effectiveMemberDepthUsdWad(pEmaDep, pSpotDep, pDepUpd, targetIdx);
        if (selfDepthUsdWad == 0) {
            return (peerOnlyHatWad, peerOnlyHatWad, peerOnlyHatWad, sigmaScaleWad);
        }

        uint256 selfWtWad = FullMath.mulDiv(uint256(mi.advWeightWad), selfDepthUsdWad, selfDepthUsdWad + L0);
        if (selfWtWad == 0) {
            return (peerOnlyHatWad, peerOnlyHatWad, peerOnlyHatWad, sigmaScaleWad);
        }

        int256 iSelfWt = int256(selfWtWad);
        int256 selfDenomWad2 = iSelfWt * int256(uint256(mi.idioVarWad)) + kappa * int256(uint256(mi.totalVarWad));

        int256 m11Full = m11Peers + (iSelfWt * bi1 * bi1) / selfDenomWad2;
        int256 m12Full = m12Peers + (iSelfWt * bi1 * bi2) / selfDenomWad2;
        int256 m22Full = m22Peers + (iSelfWt * bi2 * bi2) / selfDenomWad2;

        int256 rPreClamped = _clampReturnWad(rPreWad);
        int256 rPostClamped = _clampReturnWad(rPostWad);

        hatPreWad = _solve2x2AndProject(
            m11Full,
            m12Full,
            m22Full,
            rhs1Peers + (iSelfWt * bi1 * rPreClamped) / selfDenomWad2,
            rhs2Peers + (iSelfWt * bi2 * rPreClamped) / selfDenomWad2,
            bi1,
            bi2
        );
        hatPostWad = _solve2x2AndProject(
            m11Full,
            m12Full,
            m22Full,
            rhs1Peers + (iSelfWt * bi1 * rPostClamped) / selfDenomWad2,
            rhs2Peers + (iSelfWt * bi2 * rPostClamped) / selfDenomWad2,
            bi1,
            bi2
        );
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    function _updateMemberDepth(
        SectorConfig storage cfg,
        uint256 idx,
        uint256 activeTvlUsdWad,
        uint256 netRealRemovedUsdWad
    ) internal {
        uint32 prevDepthUpdated = _unpackUint32(cfg.packedDepthUpdated, idx);
        uint32 newSpotDepthUnits = _toDepthUnits(activeTvlUsdWad);
        if (prevDepthUpdated == 0) {
            cfg.packedEmaDepths = _packUint32(cfg.packedEmaDepths, idx, 0);
            cfg.packedLastSpotDepths = _packUint32(cfg.packedLastSpotDepths, idx, newSpotDepthUnits);
            cfg.packedDepthUpdated = _packUint32(cfg.packedDepthUpdated, idx, uint32(block.timestamp));
        } else {
            uint32 curEmaDepth = _liveEmaUint32(
                _unpackUint32(cfg.packedEmaDepths, idx),
                _unpackUint32(cfg.packedLastSpotDepths, idx),
                prevDepthUpdated
            );
            // Ratchet EMA downward ONLY on net cross-block LP withdrawals (fixes C-02 & R2-M-01)
            if (netRealRemovedUsdWad > 0 && newSpotDepthUnits < curEmaDepth) {
                uint256 remUnitsRaw = (netRealRemovedUsdWad + DEPTH_UNIT_WAD - 1) / DEPTH_UNIT_WAD;
                uint32 remUnits = remUnitsRaw > type(uint32).max ? type(uint32).max : uint32(remUnitsRaw);
                uint32 minAllowed = curEmaDepth > remUnits ? (curEmaDepth - remUnits) : 0;
                curEmaDepth = newSpotDepthUnits > minAllowed ? newSpotDepthUnits : minAllowed;
            }
            cfg.packedEmaDepths = _packUint32(cfg.packedEmaDepths, idx, curEmaDepth);
            cfg.packedLastSpotDepths = _packUint32(cfg.packedLastSpotDepths, idx, newSpotDepthUnits);
            cfg.packedDepthUpdated = _packUint32(cfg.packedDepthUpdated, idx, uint32(block.timestamp));
        }
    }

    function _effectiveMemberDepthUsdWad(uint256 pEmaDep, uint256 pSpotDep, uint256 pDepUpd, uint256 idx)
        internal
        view
        returns (uint256)
    {
        uint32 spotUnits = _unpackUint32(pSpotDep, idx);
        uint32 emaUnits = _liveEmaUint32(_unpackUint32(pEmaDep, idx), spotUnits, _unpackUint32(pDepUpd, idx));
        uint32 effUnits = spotUnits < emaUnits ? spotUnits : emaUnits;
        return uint256(effUnits) * DEPTH_UNIT_WAD;
    }

    /// @dev Verifies peer j's stored off-hours return belongs to the same regular session closure and peer j is healthy (fixes R2-M-02)
    function _isPeerReturnSameClosure(PoolId peerPoolId, uint32 storedPeerCloseTs, uint40 targetCloseTs)
        internal
        view
        returns (bool)
    {
        if (storedPeerCloseTs == 0 || targetCloseTs == 0) return false;
        uint256 target32 = uint256(uint32(targetCloseTs));
        uint256 diff =
            target32 >= storedPeerCloseTs ? (target32 - storedPeerCloseTs) : (uint256(storedPeerCloseTs) - target32);
        // Prints within the same regular session (09:30-16:00 ET) are <= 6.5h apart; consecutive sessions are >= 17.5h apart
        if (diff > 7 hours) return false;

        SessionPolicy memory peerPol = policyRegistry.getPolicy(peerPoolId);
        if (!peerPol.enabled) return false;
        SessionSnapshot memory peerSnap = oracleAdapter.evaluateSession(peerPoolId, peerPol, 0);
        if (peerSnap.state == SessionState.CORPORATE_PAUSED || peerSnap.state == SessionState.ORACLE_STALE) {
            return false;
        }
        return storedPeerCloseTs == uint32(peerSnap.lastRegularCloseAt);
    }

    function _solve2x2AndProject(
        int256 m11,
        int256 m12,
        int256 m22,
        int256 rhs1,
        int256 rhs2,
        int256 bi1,
        int256 bi2
    ) internal pure returns (int256) {
        int256 detWad2 = m11 * m22 - m12 * m12;
        if (detWad2 < 1e36) detWad2 = 1e36;

        int256 f1Wad = ((m22 * rhs1 - m12 * rhs2) * IWAD) / detWad2;
        int256 f2Wad = ((-m12 * rhs1 + m11 * rhs2) * IWAD) / detWad2;
        return (bi1 * f1Wad + bi2 * f2Wad) / IWAD;
    }

    function _applySectorConfig(
        bytes32 sectorId,
        uint128 depthRefL0UsdWad,
        uint64 kappaWad,
        SectorMemberParams[] memory members,
        bool isUpdate
    ) internal {
        SectorConfig storage cfg = sectors[sectorId];

        uint256 oldEmaDep = cfg.packedEmaDepths;
        uint256 oldSpotDep = cfg.packedLastSpotDepths;
        uint256 oldDepUpd = cfg.packedDepthUpdated;
        uint8 oldCount = cfg.memberCount;
        PoolId[8] memory oldIds;
        if (isUpdate) {
            for (uint256 i = 0; i < oldCount; i++) {
                oldIds[i] = _sectorMembers[sectorId][i].poolId;
                delete memberIndexPlusOne[sectorId][oldIds[i]];
            }
        }

        cfg.initialized = true;
        cfg.memberCount = uint8(members.length);
        cfg.depthRefL0UsdWad = depthRefL0UsdWad;
        cfg.kappaWad = kappaWad;
        cfg.packedEmaReturns = 0;
        cfg.packedLastSpotReturns = 0;
        cfg.packedReturnUpdated = 0;
        cfg.packedReturnCloseTs = 0;

        uint256 pEmaDep = 0;
        uint256 pSpotDep = 0;
        uint256 pUpd = 0;
        uint32 now32 = uint32(block.timestamp);

        for (uint256 i = 0; i < members.length; i++) {
            _sectorMembers[sectorId][i] = members[i];
            memberIndexPlusOne[sectorId][members[i].poolId] = uint8(i + 1);

            bool preserved = false;
            if (isUpdate) {
                for (uint256 k = 0; k < oldCount; k++) {
                    if (PoolId.unwrap(oldIds[k]) == PoolId.unwrap(members[i].poolId)) {
                        pEmaDep = _packUint32(pEmaDep, i, _unpackUint32(oldEmaDep, k));
                        pSpotDep = _packUint32(pSpotDep, i, _unpackUint32(oldSpotDep, k));
                        pUpd = _packUint32(pUpd, i, _unpackUint32(oldDepUpd, k));
                        preserved = true;
                        break;
                    }
                }
            }

            if (!preserved) {
                SessionPolicy memory pol = policyRegistry.getPolicy(members[i].poolId);
                if (pol.enabled) {
                    uint128 liq = poolManager.getLiquidity(members[i].poolId);
                    SessionSnapshot memory snap = oracleAdapter.evaluateSession(members[i].poolId, pol, 0);
                    uint256 tvlUsd = SessionPriceMath.virtualActiveTvlUsdWad(
                        liq, pol.stockDecimals, pol.quoteDecimals, snap.closePriceWad
                    );
                    uint32 depUnits = _toDepthUnits(tvlUsd);
                    bool regularLive =
                        (snap.state == SessionState.REGULAR_OPEN || snap.state == SessionState.REOPEN_DECAY);
                    // Only seed non-zero emaDepth during active regular market hours; withdrawals ratchet down instantly via afterRemoveLiquidity
                    pEmaDep = _packUint32(pEmaDep, i, regularLive ? depUnits : 0);
                    pSpotDep = _packUint32(pSpotDep, i, depUnits);
                    pUpd = _packUint32(pUpd, i, now32);
                }
            }
        }

        cfg.packedEmaDepths = pEmaDep;
        cfg.packedLastSpotDepths = pSpotDep;
        cfg.packedDepthUpdated = pUpd;
    }

    function _validateSector(
        bytes32 sectorId,
        uint128 depthRefL0UsdWad,
        uint64 kappaWad,
        SectorMemberParams[] calldata members
    ) internal pure {
        if (sectorId == bytes32(0)) revert InvalidSectorParameters();
        if (members.length == 0 || members.length > MAX_SECTOR_MEMBERS) revert InvalidSectorParameters();
        if (depthRefL0UsdWad < 10_000e18) revert InvalidSectorParameters();
        if (kappaWad < 0.005e18 || kappaWad > 5e18) revert InvalidSectorParameters();

        uint256 sumAdv = 0;
        for (uint256 i = 0; i < members.length; i++) {
            SectorMemberParams calldata m = members[i];
            // Enforce positive primary sector loading (HIGH-01), variance floor >= 1e12 & idioVar <= totalVar (L-01)
            if (
                m.advWeightWad == 0 || m.factor1LoadingWad <= 0 || m.idioVarWad < 1e12
                    || m.totalVarWad < m.idioVarWad || m.residScaleSigmaWad < 0.001e18
            ) {
                revert InvalidSectorParameters();
            }
            if (m.factor1LoadingWad > 5e18 || m.factor2LoadingWad > 5e18 || m.factor2LoadingWad < -5e18) {
                revert InvalidSectorParameters();
            }
            // Enforce factor-variance consistency (b1^2 + b2^2)/1e18 <= 2 * totalVarWad -> mathematically prevents int256 overflow (MEDIUM-02)
            uint256 b1Abs = uint256(int256(m.factor1LoadingWad));
            uint256 b2Abs = m.factor2LoadingWad >= 0
                ? uint256(int256(m.factor2LoadingWad))
                : uint256(-int256(m.factor2LoadingWad));
            uint256 factorVarWad = (b1Abs * b1Abs + b2Abs * b2Abs) / WAD;
            if (factorVarWad > uint256(m.totalVarWad) * 2) {
                revert InvalidSectorParameters();
            }

            sumAdv += m.advWeightWad;
            for (uint256 j = 0; j < i; j++) {
                if (PoolId.unwrap(members[j].poolId) == PoolId.unwrap(m.poolId)) {
                    revert InvalidSectorParameters();
                }
            }
        }
        if (sumAdv > 1.0001e18) revert InvalidSectorParameters();
    }

    function _liveEmaInt32(int32 emaVal, int32 lastSpotVal, uint32 updatedAt) internal view returns (int32) {
        if (updatedAt == 0 || block.timestamp <= updatedAt) return emaVal;
        uint256 dt = block.timestamp - updatedAt;
        int256 negRatioWad = -int256(FullMath.mulDiv(dt, WAD, EMA_TAU_SECONDS));
        uint256 decayWad = ContinuousCurveMath.expWad(negRatioWad);
        uint256 alphaWad = WAD - decayWad;
        int256 diff = int256(lastSpotVal) - int256(emaVal);
        int256 next = int256(emaVal) + (diff * int256(alphaWad)) / IWAD;
        return int32(next);
    }

    function _liveEmaUint32(uint32 emaVal, uint32 lastSpotVal, uint32 updatedAt) internal view returns (uint32) {
        if (updatedAt == 0 || block.timestamp <= updatedAt) return emaVal;
        uint256 dt = block.timestamp - updatedAt;
        int256 negRatioWad = -int256(FullMath.mulDiv(dt, WAD, EMA_TAU_SECONDS));
        uint256 decayWad = ContinuousCurveMath.expWad(negRatioWad);
        uint256 alphaWad = WAD - decayWad;
        int256 diff = int256(uint256(lastSpotVal)) - int256(uint256(emaVal));
        int256 next = int256(uint256(emaVal)) + (diff * int256(alphaWad)) / IWAD;
        return next <= 0 ? uint32(0) : uint32(uint256(next));
    }

    function _clampReturnWad(int256 rWad) internal pure returns (int256) {
        if (rWad > 20e18) return 20e18;
        if (rWad < -20e18) return -20e18;
        return rWad;
    }

    function _toLogMicro(int256 rWad) internal pure returns (int32) {
        int256 micro = rWad / 1e12;
        if (micro > MAX_CLAMP_LOG_MICRO) micro = MAX_CLAMP_LOG_MICRO;
        if (micro < -MAX_CLAMP_LOG_MICRO) micro = -MAX_CLAMP_LOG_MICRO;
        return int32(micro);
    }

    function _toDepthUnits(uint256 tvlUsdWad) internal pure returns (uint32) {
        uint256 units = tvlUsdWad / DEPTH_UNIT_WAD;
        return units > type(uint32).max ? type(uint32).max : uint32(units);
    }

    function _packInt32(uint256 packed, uint256 idx, int32 val) internal pure returns (uint256) {
        uint256 shift = idx << 5;
        uint256 mask = ~(uint256(0xFFFFFFFF) << shift);
        return (packed & mask) | (uint256(uint32(val)) << shift);
    }

    function _unpackInt32(uint256 packed, uint256 idx) internal pure returns (int32) {
        return int32(uint32((packed >> (idx << 5)) & 0xFFFFFFFF));
    }

    function _packUint32(uint256 packed, uint256 idx, uint32 val) internal pure returns (uint256) {
        uint256 shift = idx << 5;
        uint256 mask = ~(uint256(0xFFFFFFFF) << shift);
        return (packed & mask) | (uint256(val) << shift);
    }

    function _unpackUint32(uint256 packed, uint256 idx) internal pure returns (uint32) {
        return uint32((packed >> (idx << 5)) & 0xFFFFFFFF);
    }
}
