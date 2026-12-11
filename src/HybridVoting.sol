// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.30;

/*  OpenZeppelin v5.3 Upgradeables  */
import {Initializable} from "@openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {IHats} from "lib/hats-protocol/src/Interfaces/IHats.sol";
import {BallotPolicy} from "./libs/BallotPolicy.sol";
import {IExecutor} from "./Executor.sol";
import {VotingMath} from "./libs/VotingMath.sol";
import {VotingErrors} from "./libs/VotingErrors.sol";
import {HybridVotingProposals} from "./libs/HybridVotingProposals.sol";
import {HybridVotingCore} from "./libs/HybridVotingCore.sol";
import {HybridVotingConfig} from "./libs/HybridVotingConfig.sol";
import {IMembershipAuthority} from "./interfaces/IMembershipAuthority.sol";
import {AccessV2PermKeys} from "./libs/AccessV2PermKeys.sol";

/* ─────────────────── HybridVoting ─────────────────── */
contract HybridVoting is Initializable {
    /* ─────── Constants ─────── */
    uint8 public constant MAX_OPTIONS = 50;
    uint8 public constant MAX_CALLS = 20;
    uint8 public constant MAX_CLASSES = 8;
    // M-14: mirror of HybridVotingProposals.MAX_POLL_HATS — the enforced cap lives in the lib
    // (_initProposal), this facade copy makes the bound discoverable via the public ABI. Keep
    // the two in sync.
    uint16 public constant MAX_POLL_HATS = 100;
    uint32 public constant MAX_DURATION = 43_200; /* 30 days */
    // L-04: reconciled to match the value ENFORCED in HybridVotingProposals._validateDuration
    // (the facade constant is informational only; enforcement lives in the lib). Both are now 10.
    uint32 public constant MIN_DURATION = 10; /* 10 min floor */

    /* ─────── Data Structures ─────── */

    enum ClassStrategy {
        DIRECT, // 1 person → 100 raw points
        ERC20_BAL // balance (or sqrt) scaled
    }

    struct ClassConfig {
        ClassStrategy strategy; // DIRECT / ERC20_BAL
        uint8 slicePct; // 1..100; all classes must sum to 100
        bool quadratic; // only for token strategies
        uint256 minBalance; // sybil floor for token strategies
        address asset; // ERC20 token (if required)
        uint256[] hatIds; // voter must wear ≥1 (union)
    }

    struct PollOption {
        uint128[] classRaw; // length = classesSnapshot.length
    }

    struct Proposal {
        uint64 endTimestamp;
        uint256[] classTotalsRaw; // Σ raw from each class (len = classesSnapshot.length)
        PollOption[] options; // each option has classRaw[i]
        mapping(address => bool) hasVoted;
        IExecutor.Call[][] batches;
        uint256[] pollHatIds; // array of specific hat IDs for this poll
        bool restricted; // if true only pollHatIds can vote
        mapping(uint256 => bool) pollHatAllowed; // O(1) lookup for poll hat permission
        ClassConfig[] classesSnapshot; // Snapshot the class config to freeze semantics for this proposal
        bool executed; // finalization guard
        uint32 voterCount; // number of voters who cast a vote
    }

    /* ─────── ERC-7201 Storage ─────── */
    /// @custom:storage-location erc7201:poa.hybridvoting.v2.storage
    struct Layout {
        /* Config / Storage */
        IHats hats;
        IExecutor executor;
        mapping(address => bool) allowedTarget; // deprecated: kept for storage layout compatibility
        uint256[] creatorHatIds; // enumeration array for creator hats
        uint8 thresholdPct; // 1‑100  (min % of support for winning option)
        ClassConfig[] classes; // global N-class configuration
        /* Vote Bookkeeping */
        Proposal[] _proposals;
        /* Inline State */
        bool _paused; // Inline pausable state
        uint256 _lock; // Inline reentrancy guard state
        uint32 quorum; // minimum number of voters required (0 = disabled)
        // ─── RoleManager Phase 2 (V2) append-only tail ───
        // NOTE: this Layout is the single source of truth; HybridVotingCore/Config/Proposals all
        // re-derive the SAME ERC-7201 slot and import this struct, so appends here propagate to the
        // three libs automatically. Per-proposal override lives in a SIDE mapping keyed by
        // proposalId — NEVER a field on the Proposal struct (stride corruption). equalWeight needs
        // no field: it is realised by snapshotting a synthetic DIRECT class at proposal creation.
        mapping(uint256 => uint32) proposalQuorumOverride; // proposalId => override (0 = none)
        address configAdmin; // reserved historical slot; no authority
        // Required MembershipAuthority; zero means an inactive, unmigrated module.
        address membershipAuthority;
        uint256 classSubjectSeq; // stable-classId ALLOCATOR (monotonic; ++ starts at 1; 0 = unallocated)
        mapping(uint256 => uint256) classIdOfIdx; // positional classIdx → stable classId (the idx→classId linkage)
        mapping(uint256 => uint256) classSubject; // stable classId → subjectId (0 ⇒ fall back to legacy hatIds)
        mapping(uint256 => mapping(uint256 => uint256)) proposalClassSubjects; // proposalId → classIdx → subjectId (immutable snapshot)
        // Per-proposal creation timestamp — the authority-path activation-gate anchor (anti-packing,
        // §4). A SIDE mapping keyed by proposalId, NEVER a Proposal-struct field (stride is frozen).
        mapping(uint256 => uint64) proposalCreatedAt;
    }

    bytes32 private constant _STORAGE_SLOT = keccak256("poa.hybridvoting.v2.storage");

    function _layout() private pure returns (Layout storage s) {
        bytes32 slot = _STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /* ─────────── Inline Context Implementation ─────────── */
    function _msgSender() internal view returns (address addr) {
        assembly {
            addr := caller()
        }
    }

    /* ─────────── Inline Pausable Implementation ─────────── */
    modifier whenNotPaused() {
        _checkNotPaused();
        _;
    }

    function _checkNotPaused() private view {
        if (_layout()._paused) revert VotingErrors.Paused();
    }

    function paused() external view returns (bool) {
        return _layout()._paused;
    }

    function _pause() internal {
        _layout()._paused = true;
    }

    function _unpause() internal {
        _layout()._paused = false;
    }

    /* ─────── Events ─────── */
    event HatSet(HatType hatType, uint256 hat, bool allowed);
    event ExecutorUpdated(address newExec);
    event ThresholdPctSet(uint8 pct);
    event QuorumSet(uint32 quorum);
    // V2 (RoleManager Phase 2): scoped config admin set/cleared. ProposalConfigV2 + ClassHatSet are
    // declared/emitted in the libraries that own the mutation (HybridVotingProposals / -Config).
    event ConfigAdminSet(address indexed admin);
    // Authority changes cannot restore the retired Hats permission path.
    event MembershipAuthoritySet(address indexed authority);

    /* ─────── Initialiser ─────── */
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address executor_, uint8 thresholdPct_, uint32 quorum_, ClassConfig[] calldata initialClasses)
        external
        initializer
    {
        if (executor_ == address(0)) {
            revert VotingErrors.ZeroAddress();
        }

        VotingMath.validateThreshold(thresholdPct_);

        Layout storage l = _layout();
        l.executor = IExecutor(executor_);
        l._paused = false; // Initialize paused state
        l._lock = 0; // Initialize reentrancy guard state

        l.thresholdPct = thresholdPct_;
        emit ThresholdPctSet(thresholdPct_);

        // Deploy-time voter-count quorum (0 = disabled). Mirrors setConfig(QUORUM) — the
        // event is emitted here too so the subgraph indexes the genesis value from logs.
        l.quorum = quorum_;
        emit QuorumSet(quorum_);

        // initialTargets parameter kept for ABI compatibility but not used;
        // HybridVoting passes batches directly to Executor without target restrictions.

        // Use library for class initialization
        HybridVotingConfig.validateAndInitClasses(initialClasses);
    }

    /* ─────── Governance setters (executor‑gated) ─────── */
    modifier onlyExecutor() {
        _checkExecutor();
        _;
    }

    function _checkExecutor() private view {
        if (_msgSender() != address(_layout().executor)) revert VotingErrors.Unauthorized();
    }

    // Class configuration remains governed by the Executor.

    /// @notice Set the org's nonzero MembershipAuthority. Governance-only; no legacy rollback.
    function setMembershipAuthority(address authority) external onlyExecutor {
        if (authority == address(0)) revert VotingErrors.ZeroAddress();
        _layout().membershipAuthority = authority;
        emit MembershipAuthoritySet(authority);
    }

    /// @notice Bind positional class index `classIdx` to authority subject `subjectId` (§4). Allocates
    ///         the stable classId for `classIdx` on first use (`classId = ++classSubjectSeq`) and
    ///         records the idx→classId linkage; later calls reuse it. `subjectId == 0` clears the
    ///         binding (class falls back to its legacy `hatIds`). AUTH: executor only.
    /// @dev Class-config edits that reorder/replace classes re-call this per affected idx — the stable
    ///      id follows governance's explicit re-assignment, not positional churn. Emits ClassSubjectSet.
    function setClassSubject(uint256 classIdx, uint256 subjectId) external onlyExecutor {
        HybridVotingConfig.setClassSubject(classIdx, subjectId);
    }

    /// @notice The stable classId bound to positional class index `classIdx` (0 = unallocated).
    function classIdOfIndex(uint256 classIdx) external view returns (uint256 classId) {
        return _layout().classIdOfIdx[classIdx];
    }

    /// @notice The subject id bound to stable class id `classId` (0 = none / falls back to hatIds).
    function classSubjectOf(uint256 classId) external view returns (uint256 subjectId) {
        return _layout().classSubject[classId];
    }

    /// @notice The immutable per-proposal subject snapshot for `(proposalId, classIdx)` (0 = none).
    function proposalClassSubject(uint256 proposalId, uint256 classIdx) external view returns (uint256 subjectId) {
        return _layout().proposalClassSubjects[proposalId][classIdx];
    }

    /// @notice The org's authority, or zero for an inactive, unmigrated module.
    function membershipAuthority() external view returns (address) {
        return _layout().membershipAuthority;
    }

    /// @notice Proposal `id`'s creation timestamp — the authority-path activation-gate anchor.
    function proposalCreatedAt(uint256 id) external view exists(id) returns (uint64) {
        return _layout().proposalCreatedAt[id];
    }

    function pause() external onlyExecutor {
        BallotPolicy.layout().resumeAt = uint64(block.timestamp) + BallotPolicy.MAX_PAUSE;
        _pause();
    }

    function recoverExpiredPause() external {
        if (_layout()._paused && BallotPolicy.recoverPause()) _unpause();
    }

    function proposalPolicy(uint256 id) external view exists(id) returns (BallotPolicy.Snapshot memory) {
        return BallotPolicy.layout().snapshots[id];
    }

    /// @notice Set timing for future binding proposals. The governor's existing duration bounds still apply.
    /// @dev A zero delay allows execution as soon as voting closes. A zero window disables expiry.
    function setBindingTiming(uint32 minimumVoteMinutes, uint32 reviewDelaySeconds, uint32 executionWindowSeconds)
        external
        onlyExecutor
    {
        BallotPolicy.setTiming(minimumVoteMinutes, reviewDelaySeconds, executionWindowSeconds, MAX_DURATION);
    }

    /// @notice Organization-configured timing. Zero minimum means the governor's existing voting floor applies.
    function bindingTiming()
        external
        view
        returns (uint32 minimumVoteMinutes, uint32 reviewDelaySeconds, uint32 executionWindowSeconds)
    {
        return BallotPolicy.timing();
    }

    function unpause() external onlyExecutor {
        _unpause();
    }

    /* ─────── Hat Management ─────── */

    enum HatType {
        CREATOR
    }

    /* ─────── N-Class Configuration ─────── */
    function setClasses(ClassConfig[] calldata newClasses) external onlyExecutor {
        HybridVotingConfig.setClasses(newClasses);
    }

    /// @notice Add a single hat to class `classIdx`'s voter set (incremental; slices untouched).
    /// @dev executor only. Kills the read-modify-write of a full setClasses for one hat.
    function addHatToClass(uint8 classIdx, uint256 hatId) external onlyExecutor {
        HybridVotingConfig.addHatToClass(classIdx, hatId);
    }

    /// @notice Remove a single hat from class `classIdx`'s voter set (incremental; slices untouched).
    /// @dev executor only.
    function removeHatFromClass(uint8 classIdx, uint256 hatId) external onlyExecutor {
        HybridVotingConfig.removeHatFromClass(classIdx, hatId);
    }

    function getClasses() external view returns (ClassConfig[] memory) {
        return _layout().classes;
    }

    function getProposalClasses(uint256 id) external view exists(id) returns (ClassConfig[] memory) {
        return _layout()._proposals[id].classesSnapshot;
    }

    /* ─────── Configuration Setters ─────── */
    enum ConfigKey {
        THRESHOLD,
        TARGET_ALLOWED, // deprecated: kept for enum ordering compatibility
        EXECUTOR,
        QUORUM
    }

    function setConfig(ConfigKey key, bytes calldata value) external onlyExecutor {
        Layout storage l = _layout();

        if (key == ConfigKey.THRESHOLD) {
            uint8 q = abi.decode(value, (uint8));
            VotingMath.validateThreshold(q);
            l.thresholdPct = q;
            emit ThresholdPctSet(q);
        } else if (key == ConfigKey.EXECUTOR) {
            address newExecutor = abi.decode(value, (address));
            if (newExecutor == address(0)) revert VotingErrors.ZeroAddress();
            l.executor = IExecutor(newExecutor);
            emit ExecutorUpdated(newExecutor);
        } else if (key == ConfigKey.QUORUM) {
            uint32 q = abi.decode(value, (uint32));
            l.quorum = q;
            emit QuorumSet(q);
        }
    }

    /* ─────── Helpers & modifiers ─────── */
    modifier onlyCreator() {
        _checkCreator();
        _;
    }

    modifier exists(uint256 id) {
        _checkExists(id);
        _;
    }

    modifier isExpired(uint256 id) {
        _checkExpired(id);
        _;
    }

    function _checkCreator() private view {
        Layout storage l = _layout();
        if (_msgSender() != address(l.executor)) {
            address a = l.membershipAuthority;
            if (a == address(0)) revert VotingErrors.ZeroAddress();
            bool canCreate = IMembershipAuthority(a).hasPerm(_msgSender(), AccessV2PermKeys.HV_CREATE, bytes32(0)) != 0;
            if (!canCreate) revert VotingErrors.Unauthorized();
        }
    }

    function _checkExists(uint256 id) private view {
        if (id >= _layout()._proposals.length) revert VotingErrors.InvalidProposal();
    }

    function _checkExpired(uint256 id) private view {
        if (block.timestamp <= _layout()._proposals[id].endTimestamp) revert VotingErrors.VotingOpen();
    }

    /* ─────── Proposal creation ─────── */
    function createProposal(
        bytes calldata title,
        bytes32 descriptionHash,
        uint32 minutesDuration,
        uint8 numOptions,
        IExecutor.Call[][] calldata batches,
        uint256[] calldata hatIds
    ) external onlyCreator whenNotPaused {
        HybridVotingProposals.createProposal(title, descriptionHash, minutesDuration, numOptions, batches, hatIds);
    }

    /// @notice Create a proposal with a per-proposal quorum override and/or equalWeight tally.
    /// @dev Adds per-proposal overrides alongside the original createProposal selector:
    ///      - `quorumOverride`/`equalWeight` are only allowed on RESTRICTED polls (`hatIds.length > 0`);
    ///        an unrestricted proposal MUST pass 0/false or it reverts (InvalidQuorum).
    ///      - Binding proposals require the full electorate and original classes, and reserve the final
    ///        no-action option for rejection. Restricted proposals can only signal.
    ///      - Non-executable signal polls: effective quorum = override.
    ///      - `equalWeight` snapshots a single synthetic DIRECT class {slicePct:100, hatIds: pollHatIds}
    ///        so every eligible voter counts once regardless of token balances; vote()/announceWinner()
    ///        machinery is unchanged.
    function createProposalV2(
        bytes calldata title,
        bytes32 descriptionHash,
        uint32 minutesDuration,
        uint8 numOptions,
        IExecutor.Call[][] calldata batches,
        uint256[] calldata hatIds,
        uint32 quorumOverride,
        bool equalWeight
    ) external onlyCreator whenNotPaused {
        HybridVotingProposals.createProposalV2(
            title, descriptionHash, minutesDuration, numOptions, batches, hatIds, quorumOverride, equalWeight
        );
    }

    /* ─────── Voting ─────── */
    function vote(uint256 id, uint8[] calldata idxs, uint8[] calldata weights) external exists(id) whenNotPaused {
        HybridVotingCore.vote(id, idxs, weights);
    }

    /* ─────── Winner & execution ─────── */
    function announceWinner(uint256 id)
        external
        exists(id)
        isExpired(id)
        whenNotPaused
        returns (uint256 winner, bool valid)
    {
        return HybridVotingCore.announceWinner(id);
    }

    /* ─────── Targeted View Functions ─────── */
    function proposalsCount() external view returns (uint256) {
        return _layout()._proposals.length;
    }

    function thresholdPct() external view returns (uint8) {
        return _layout().thresholdPct;
    }

    function quorum() external view returns (uint32) {
        return _layout().quorum;
    }

    function creatorHats() external view returns (uint256[] memory) {
        return _layout().creatorHatIds;
    }

    function pollRestricted(uint256 id) external view exists(id) returns (bool) {
        return _layout()._proposals[id].restricted;
    }

    /// @notice Unix timestamp at which voting on proposal `id` closes.
    /// @dev L-05: real end-timestamp getter that backs HybridVotingLens (previously the lens
    ///      returned 0 / a tautology because this value was not exposed).
    function proposalEndTimestamp(uint256 id) external view exists(id) returns (uint64) {
        return _layout()._proposals[id].endTimestamp;
    }

    function pollHatAllowed(uint256 id, uint256 hat) external view exists(id) returns (bool) {
        return _layout()._proposals[id].pollHatAllowed[hat];
    }

    /// @notice Per-proposal quorum override (0 = none / legacy proposal). See createProposalV2.
    function proposalQuorumOverride(uint256 id) external view exists(id) returns (uint32) {
        return _layout().proposalQuorumOverride[id];
    }

    /// @notice Historical config-admin address, retained only for reading old state.
    function configAdmin() external view returns (address) {
        return _layout().configAdmin;
    }

    function executor() external view returns (address) {
        return address(_layout().executor);
    }

    function hats() external view returns (address) {
        return address(_layout().hats);
    }
}
