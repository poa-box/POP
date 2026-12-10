// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

/*──────── OpenZeppelin Upgradeables ────────*/
import {Initializable} from "@openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {ContextUpgradeable} from "@openzeppelin-contracts-upgradeable/contracts/utils/ContextUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/*────────── Internal Libraries ──────────*/
import {TaskPerm} from "./libs/TaskPerm.sol";
import {BudgetLib} from "./libs/BudgetLib.sol";
import {ValidationLib} from "./libs/ValidationLib.sol";

/*────────── External Hats interface ──────────*/
import {IHats} from "lib/hats-protocol/src/Interfaces/IHats.sol";
import {SubjectSet} from "./libs/SubjectSet.sol";
import {IMembershipAuthority} from "./interfaces/IMembershipAuthority.sol";
import {AccessV2PermKeys} from "./libs/AccessV2PermKeys.sol";

/*────────── External Interfaces ──────────*/
interface IParticipationToken is IERC20 {
    function mint(address, uint256) external;
    function issuanceLimits() external view returns (uint256, uint256, uint256);
}

/*────────────────────── Contract ───────────────────────*/
contract TaskManager is Initializable, ContextUpgradeable {
    using SafeERC20 for IERC20;
    using BudgetLib for BudgetLib.Budget;
    using ValidationLib for address;
    using ValidationLib for bytes;

    /*──────── Errors ───────*/
    /// @notice Project or task ID does not exist (or task id beyond `nextTaskId`).
    error NotFound();
    /// @notice Task status forbids this transition (e.g. completing an unclaimed task).
    error BadStatus();
    /// @notice Caller does not wear any creator hat and is not the executor.
    error NotCreator();
    error LegacyConfigRemoved();
    /// @notice Caller is not the task's current claimer.
    error NotClaimer();
    /// @notice Caller is not the configured executor.
    error NotExecutor();
    /// @notice Caller is not the bootstrap deployer (or bootstrap phase is over).
    error NotDeployer();
    /// @notice Caller lacks the hat-derived permission and is not a project manager.
    error Unauthorized();
    /// @notice Address has not applied to this task.
    error NotApplicant();
    /// @notice Applicant has already submitted an application for this task.
    error AlreadyApplied();
    /// @notice Task is application-only; caller used the direct-claim path.
    error RequiresApplication();
    /// @notice Task does not accept applications; caller used the application path.
    error NoApplicationRequired();
    /// @notice Bootstrap task referenced a project index outside the project array.
    error InvalidIndex();
    /// @notice Claimer attempted to complete their own task without SELF_REVIEW permission.
    error SelfReviewNotAllowed();
    /// @notice Parallel calldata arrays have mismatched lengths.
    error ArrayLengthMismatch();
    /// @notice Batch input array is empty.
    error EmptyBatch();
    /// @notice Caller is neither the executor nor a wearer of any organizer hat.
    error NotOrganizer();
    /// @notice CAS guard: caller-supplied current folders root does not match storage.
    /// @param expected Root the caller believed was current.
    /// @param actual   Root that is actually current on-chain.
    error FoldersRootStale(bytes32 expected, bytes32 actual);
    /// @notice Non-zero absolute deadline supplied at task creation must be in the future.
    error InvalidDeadline();
    error BountyAccountingPending();
    error BudgetApprovalRequired();
    event ProjectBountyFundingSet(bytes32 indexed project, address indexed token, uint256 allocation);
    event BountyAccountingReconciled(uint256 nextTaskId, bool complete);

    /*──────── Constants ─────*/
    bytes4 public constant MODULE_ID = 0x54534b32; // "TSK2"

    /*──────── Enums ─────*/
    enum HatType {
        CREATOR
    }

    enum ConfigKey {
        EXECUTOR,
        CREATOR_HAT_ALLOWED,
        ROLE_PERM,
        PROJECT_ROLE_PERM,
        BOUNTY_CAP,
        PROJECT_MANAGER,
        PROJECT_CAP,
        ORGANIZER_HAT_ALLOWED
    }

    /*──────── Data Types ────*/
    enum Status {
        UNCLAIMED,
        CLAIMED,
        SUBMITTED,
        COMPLETED,
        CANCELLED
    }

    struct Task {
        bytes32 projectId; // slot 1: full 32 bytes
        uint96 payout; // slot 2: 12 bytes (supports up to 7e28, well over 1e24 cap), voting token payout
        address claimer; // slot 2: 20 bytes (total 32 bytes in slot 2)
        uint96 bountyPayout; // slot 3: 12 bytes, additional payout in bounty currency
        bool requiresApplication; // slot 3: 1 byte
        Status status; // slot 3: 1 byte (enum fits in 1 byte)
        address bountyToken; // slot 4: 20 bytes (optimized packing: small fields grouped together)
        // ─── Deadlines (v6) ─── appended only: pre-v6 tasks read zeros = "no deadlines".
        uint48 absoluteDeadline; // slot 4: 6 bytes — unix cutoff for any claim (0 = none)
        uint32 completionWindow; // slot 4: 4 bytes — per-claim submission window in seconds (0 = none)
        uint48 claimDeadline; // slot 5: 6 bytes — current claim's deadline, set on claim/assign/approve (0 = none)
    }

    struct Project {
        mapping(address => bool) managers; // slot 0: mapping (full slot)
        uint128 cap; // slot 1: 16 bytes — PT cap (0 = unlimited, minted tokens)
        uint128 spent; // slot 1: 16 bytes — PT committed spend
        bool exists; // slot 2: 1 byte (separate slot for cleaner access)
        // Bounty budgets use BudgetLib semantics: cap 0 = DISABLED, UNLIMITED = no limit
        mapping(address => BudgetLib.Budget) bountyBudgets; // per-token ERC-20 budget
    }

    /*──────── Bootstrap Config Structs ───────*/
    struct BootstrapProjectConfig {
        bytes title;
        bytes32 metadataHash;
        uint256 cap;
        address[] managers;
        uint256[] createHats;
        uint256[] claimHats;
        uint256[] reviewHats;
        uint256[] assignHats;
        address[] bountyTokens;
        uint256[] bountyCaps;
    }

    struct BootstrapTaskConfig {
        uint8 projectIndex; // References project in same batch (0 for first project)
        uint256 payout;
        bytes title;
        bytes32 metadataHash;
        address bountyToken;
        uint256 bountyPayout;
        bool requiresApplication;
    }

    struct CreateTaskInput {
        uint256 payout;
        bytes title;
        bytes32 metadataHash;
        address bountyToken;
        uint256 bountyPayout;
        bool requiresApplication;
        uint48 absoluteDeadline; // unix cutoff (0 = none); must be in the future when set
        uint32 completionWindow; // per-claim submission window in seconds (0 = none)
    }

    /*──────── Storage (ERC-7201) ───────*/
    struct Layout {
        mapping(bytes32 => Project) _projects;
        mapping(uint256 => Task) _tasks;
        IHats hats;
        IParticipationToken token;
        uint256[] creatorHatIds; // enumeration array for creator hats
        uint48 nextTaskId;
        uint48 nextProjectId;
        address executor; // 20 bytes + 2*6 bytes = 32 bytes (one slot)
        mapping(uint256 => uint8) rolePermGlobal; // hat ID => permission mask
        mapping(bytes32 => mapping(uint256 => uint8)) rolePermProj; // project => hat ID => permission mask
        uint256[] permissionHatIds; // enumeration array for hats with permissions
        mapping(uint256 => address[]) taskApplicants; // task ID => array of applicants
        mapping(uint256 => mapping(address => bytes32)) taskApplications; // task ID => applicant => application hash
        address deployer; // OrgDeployer address for bootstrap operations
        mapping(uint256 => uint256) projectPermHatRefCount; // hat ID => number of projects with non-zero project mask
        // ─── Folders (v3) ───
        // Folder tree (names, parents, ordering, project assignments) lives off-chain in IPFS.
        // Only the root hash is on-chain; reorganization = swap the hash via setFolders.
        bytes32 foldersRoot;
        uint256[] organizerHatIds; // hats authorized to reorganize the folder tree
        // ─── Role customization (configAdmin) ───
        // Reserved historical config-admin slot; no longer grants any permission.
        address configAdmin;
        // Required MembershipAuthority; zero means an inactive, unmigrated module.
        address membershipAuthority;
        mapping(address => uint256) bountyReserved;
        mapping(bytes32 => uint256) openTasks;
        mapping(bytes32 => bool) approvedShareBudget;
        mapping(bytes32 => mapping(address => bool)) approvedBountyBudget;
        uint48 bountyMigrationCursor;
        uint48 bountyMigrationEnd;
        bool bountyAccountingReady;
        mapping(bytes32 => mapping(address => uint256)) projectFunding;
        mapping(bytes32 => mapping(address => uint256)) projectReserved;
        mapping(address => uint256) totalFunding;
        mapping(bytes32 => uint256) fundedTokens;
        // Sum of max(allocated, committed) across projects, including unallocated legacy commitments.
        mapping(address => uint256) requiredBacking;
    }

    bytes32 private constant _STORAGE_SLOT = keccak256("poa.taskmanager.storage");

    function _layout() private pure returns (Layout storage s) {
        bytes32 slot = _STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /*──────── Events ───────*/
    /// @notice The org's nonzero MembershipAuthority pointer changed.
    event MembershipAuthoritySet(address indexed authority);
    /// @notice A role hat of `hatType` was added or removed from its enumeration array.
    event HatSet(HatType hatType, uint256 hat, bool allowed);
    /// @notice A project was created. `metadataHash` is an IPFS CID — not stored on-chain.
    event ProjectCreated(bytes32 indexed id, bytes title, bytes32 metadataHash, uint256 cap);
    /// @notice The participation-token cap on a project changed.
    event ProjectCapUpdated(bytes32 indexed id, uint256 oldCap, uint256 newCap);
    /// @notice A project manager was added or removed.
    event ProjectManagerUpdated(bytes32 indexed id, address indexed manager, bool isManager);
    /// @notice A project and all of its hat-permission overrides were deleted.
    event ProjectDeleted(bytes32 indexed id);
    /// @notice A hat's project-specific permission mask was updated.
    event ProjectRolePermSet(bytes32 indexed id, uint256 indexed hatId, uint8 mask);
    /// @notice A hat's GLOBAL permission mask changed via `setConfig(ROLE_PERM, ...)`.
    /// @dev Mirrors `ProjectRolePermSet` minus the project id. Indexers track which
    ///      hats have which `TaskPerm` bits at the org level; `setProjectRolePerm`
    ///      handles the per-project override.
    event RolePermSet(uint256 indexed hatId, uint8 mask);
    /// @notice A per-project bounty-token cap changed.
    event BountyCapSet(bytes32 indexed projectId, address indexed token, uint256 oldCap, uint256 newCap);
    /// @notice The IPFS root for this org's folder tree changed.
    /// @dev Subgraph consumers resolve the JSON off-chain at `newRoot`. `oldRoot` lets indexers chain revisions.
    event FoldersUpdated(bytes32 indexed newRoot, bytes32 indexed oldRoot, address indexed sender);
    /// @notice A hat was added to or removed from the organizer-hat array.
    event OrganizerHatAllowed(uint256 indexed hatId, bool allowed);
    /// @notice The secondary config admin (may set global ROLE_PERM masks) changed.
    event ConfigAdminSet(address indexed admin);

    /// @notice A new task was created under `project`.
    event TaskCreated(
        uint256 indexed id,
        bytes32 indexed project,
        uint256 payout,
        address bountyToken,
        uint256 bountyPayout,
        bool requiresApplication,
        bytes title,
        bytes32 metadataHash
    );
    /// @notice An unclaimed task's mutable fields were updated.
    event TaskUpdated(
        uint256 indexed id, uint256 payout, address bountyToken, uint256 bountyPayout, bytes title, bytes32 metadataHash
    );
    /// @notice A claimer submitted work for review.
    event TaskSubmitted(uint256 indexed id, bytes32 submissionHash);
    /// @notice A task was claimed by `claimer`.
    event TaskClaimed(uint256 indexed id, address indexed claimer);
    /// @notice A task was assigned to `assignee` by `assigner` (bypasses claim flow).
    event TaskAssigned(uint256 indexed id, address indexed assignee, address indexed assigner);
    /// @notice A task was marked completed and payouts/bounties were dispatched.
    event TaskCompleted(uint256 indexed id, address indexed completer);
    /// @notice A task was cancelled and its budget reservations rolled back.
    event TaskCancelled(uint256 indexed id, address indexed canceller);
    /// @notice A submitted task was rejected and reverted to CLAIMED for resubmission.
    event TaskRejected(uint256 indexed id, address indexed rejector, bytes32 rejectionHash);
    /// @notice An applicant submitted an application for a task that requires one.
    event TaskApplicationSubmitted(uint256 indexed id, address indexed applicant, bytes32 applicationHash);
    /// @notice An application was approved and the task moved to CLAIMED for `applicant`.
    event TaskApplicationApproved(uint256 indexed id, address indexed applicant, address indexed approver);
    /// @notice A task's deadline configuration was set at creation or changed via `updateTask`.
    /// @dev `absoluteDeadline` is a unix cutoff (0 = none); `completionWindow` is the per-claim
    ///      submission window in seconds (0 = none). Emitted at creation only when at least one
    ///      value is non-zero; emitted on update whenever either value changes.
    event TaskDeadlinesSet(uint256 indexed id, uint48 absoluteDeadline, uint32 completionWindow);
    /// @notice The current claim's submission deadline changed (claim/assign/approve start,
    ///         reject reset, window edit adjustment, or clear). Emitted only on value change.
    event TaskClaimDeadlineSet(uint256 indexed id, uint48 claimDeadline);
    /// @notice An expired claim was taken over: `previousClaimer` lost the task to `newClaimer`.
    /// @dev Always followed in the same tx by the lifecycle event recording the new claim
    ///      (`TaskClaimed`, `TaskAssigned`, or `TaskApplicationApproved`).
    event TaskClaimExpired(uint256 indexed id, address indexed previousClaimer, address indexed newClaimer);
    /// @notice A CLAIMED task was released back to the pool; `previousClaimer` is cleared.
    /// @dev `caller == previousClaimer` is a self-release; otherwise an ASSIGN holder released an
    ///      expired claim. Followed by `TaskClaimDeadlineSet(id, 0)` if a window was running.
    event TaskUnclaimed(uint256 indexed id, address indexed previousClaimer, address indexed caller);
    /// @notice The executor address was set or changed.
    event ExecutorUpdated(address newExecutor);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /*──────── Initialiser ───────*/
    /**
     * @notice One-time proxy initializer. Wires the org's PT, authority subjects, executor, and
     *         (optional) bootstrap deployer; seeds the creator-hat array.
     * @param tokenAddress    Participation token (must implement `mint`).
     * @param creatorHats     Initial hat IDs allowed to create projects.
     * @param executorAddress Executor address (DAO execution layer).
     * @param deployerAddress OrgDeployer address for `bootstrapProjectsAndTasks`; may be zero.
     */
    function initialize(
        address tokenAddress,
        uint256[] calldata creatorHats,
        address executorAddress,
        address deployerAddress
    ) external initializer {
        tokenAddress.requireNonZeroAddress();
        executorAddress.requireNonZeroAddress();

        __Context_init();

        Layout storage l = _layout();
        l.token = IParticipationToken(tokenAddress);
        l.executor = executorAddress;
        l.bountyAccountingReady = true;
        l.deployer = deployerAddress; // Can be address(0) if bootstrap not needed

        // Initialize creator subject IDs; authority wiring follows in the deployment transaction.
        for (uint256 i; i < creatorHats.length;) {
            SubjectSet.set(l.creatorHatIds, creatorHats[i], true);
            emit HatSet(HatType.CREATOR, creatorHats[i], true);
            unchecked {
                ++i;
            }
        }

        emit ExecutorUpdated(executorAddress);
    }

    /*──────── Internal Check Functions ─────*/
    /// @dev Caller must wear a creator hat or be the executor; reverts NotCreator otherwise.
    function _requireCreator() internal view {
        Layout storage l = _layout();
        address s = _msgSender();
        if (!_hasCreatorHat(s) && s != l.executor) revert NotCreator();
    }

    /// @dev Reverts NotFound if the project does not exist.
    function _requireProjectExists(bytes32 pid) internal view {
        if (!_layout()._projects[pid].exists) revert NotFound();
    }

    /// @dev Reverts NotExecutor if the caller is not the configured executor.
    function _requireExecutor() internal view {
        if (_msgSender() != _layout().executor) revert NotExecutor();
    }

    /// @dev Caller must be the executor or wear any hat in `organizerHatIds`; reverts NotOrganizer otherwise.
    function _requireOrganizer() internal view {
        Layout storage l = _layout();
        address s = _msgSender();
        if (s == l.executor) return;
        address a = l.membershipAuthority;
        if (!_authorityHoldsAny(a, l.organizerHatIds, s)) revert NotOrganizer();
    }

    /// @dev Caller must hold CREATE permission on `pid` (or be a project manager / executor).
    function _requireCanCreate(bytes32 pid) internal view {
        _checkPerm(pid, TaskPerm.CREATE);
    }

    /// @dev Caller must hold CLAIM permission on the task's project.
    function _requireCanClaim(uint256 tid) internal view {
        _checkPerm(_layout()._tasks[tid].projectId, TaskPerm.CLAIM);
    }

    /// @dev Caller must hold ASSIGN permission on `pid`.
    function _requireCanAssign(bytes32 pid) internal view {
        _checkPerm(pid, TaskPerm.ASSIGN);
    }

    /*──────── Project Logic ─────*/

    /**
     * @notice Create a new project
     * @dev Uses BootstrapProjectConfig struct to avoid stack-too-deep with 10+ calldata arrays.
     *      The caller (msg.sender) is automatically added as a project manager.
     * @param p  Project configuration (title, metadataHash, cap, managers, hat arrays, bounty budgets)
     */
    function createProject(BootstrapProjectConfig calldata p) external returns (bytes32 projectId) {
        _requireCreator();
        // Governance sets TM_PERMS on the authority. Never accept an ineffective legacy mask.
        if (p.createHats.length + p.claimHats.length + p.reviewHats.length + p.assignHats.length != 0) {
            revert LegacyConfigRemoved();
        }
        projectId = _createProjectCore(
            p.title,
            p.metadataHash,
            p.cap,
            p.managers,
            p.createHats,
            p.claimHats,
            p.reviewHats,
            p.assignHats,
            _msgSender()
        );
        Layout storage l = _layout();
        if (_msgSender() == l.executor || TaskPerm.has(_permMask(_msgSender(), projectId), TaskPerm.BUDGET)) {
            l.approvedShareBudget[projectId] = true;
            _initBountyBudgets(projectId, p.bountyTokens, p.bountyCaps);
        } else if (p.cap != 0 || p.bountyTokens.length != 0 || p.bountyCaps.length != 0) {
            revert BudgetApprovalRequired();
        }
        // A creator can open an unfunded project. Governance or a budget editor activates its budgets.
    }

    function _createProjectCore(
        bytes calldata title,
        bytes32 metadataHash,
        uint256 cap,
        address[] calldata managers,
        uint256[] calldata createHats,
        uint256[] calldata claimHats,
        uint256[] calldata reviewHats,
        uint256[] calldata assignHats,
        address defaultManager
    ) internal returns (bytes32 projectId) {
        ValidationLib.requireValidTitle(title);
        ValidationLib.requireValidCapAmount(cap);

        Layout storage l = _layout();
        projectId = bytes32(uint256(l.nextProjectId++));
        Project storage p = l._projects[projectId];
        p.cap = uint128(cap);
        p.exists = true;

        emit ProjectCreated(projectId, title, metadataHash, cap);

        /* managers */
        if (defaultManager != address(0)) {
            p.managers[defaultManager] = true;
            emit ProjectManagerUpdated(projectId, defaultManager, true);
        }
        for (uint256 i; i < managers.length;) {
            managers[i].requireNonZeroAddress();
            p.managers[managers[i]] = true;
            emit ProjectManagerUpdated(projectId, managers[i], true);
            unchecked {
                ++i;
            }
        }
    }

    function _initBountyBudgets(bytes32 projectId, address[] calldata bountyTokens, uint256[] calldata bountyCaps)
        internal
    {
        if (bountyTokens.length != bountyCaps.length) revert ArrayLengthMismatch();
        if (bountyTokens.length == 0) return;

        Project storage p = _layout()._projects[projectId];
        for (uint256 i; i < bountyTokens.length;) {
            bountyTokens[i].requireNonZeroAddress();
            ValidationLib.requireValidCapAmount(bountyCaps[i]);
            _layout().approvedBountyBudget[projectId][bountyTokens[i]] = true;
            p.bountyBudgets[bountyTokens[i]].cap = uint128(bountyCaps[i]);
            emit BountyCapSet(projectId, bountyTokens[i], 0, bountyCaps[i]);
            unchecked {
                ++i;
            }
        }
    }

    /**
     * @notice Delete a project after its tasks settle and its bounty allocations are released.
     * @dev The executor or a project creator with explicit budget authority may delete it.
     * @param pid Project ID to delete.
     */
    function deleteProject(bytes32 pid) external {
        _requireCreator();
        _requireBudgetEditor(pid);
        Layout storage l = _layout();
        Project storage p = l._projects[pid];
        if (!p.exists) revert NotFound();

        if (!l.bountyAccountingReady || l.openTasks[pid] != 0 || l.fundedTokens[pid] != 0) {
            revert BountyAccountingPending();
        }
        delete l._projects[pid];
        emit ProjectDeleted(pid);
    }

    /**
     * @notice Bootstrap initial projects and tasks during org deployment
     * @dev Only callable by deployer (OrgDeployer) during bootstrap phase
     * @param projects Array of project configurations to create
     * @param tasks Array of task configurations (reference projects by index)
     * @return projectIds Array of created project IDs
     */
    function bootstrapProjectsAndTasks(BootstrapProjectConfig[] calldata projects, BootstrapTaskConfig[] calldata tasks)
        external
        returns (bytes32[] memory projectIds)
    {
        Layout storage l = _layout();
        if (_msgSender() != l.deployer) revert NotDeployer();

        projectIds = new bytes32[](projects.length);

        // Create all projects (executor is not auto-added as manager, use managers array)
        for (uint256 i; i < projects.length;) {
            projectIds[i] = _createProjectCore(
                projects[i].title,
                projects[i].metadataHash,
                projects[i].cap,
                projects[i].managers,
                projects[i].createHats,
                projects[i].claimHats,
                projects[i].reviewHats,
                projects[i].assignHats,
                address(0) // No default manager - use explicit managers array
            );
            l.approvedShareBudget[projectIds[i]] = true;
            _initBountyBudgets(projectIds[i], projects[i].bountyTokens, projects[i].bountyCaps);
            unchecked {
                ++i;
            }
        }

        // Create all tasks referencing projects by index
        for (uint256 i; i < tasks.length;) {
            if (tasks[i].projectIndex >= projects.length) revert InvalidIndex();
            bytes32 pid = projectIds[tasks[i].projectIndex];
            _createTask(
                tasks[i].payout,
                tasks[i].title,
                tasks[i].metadataHash,
                pid,
                tasks[i].requiresApplication,
                tasks[i].bountyToken,
                tasks[i].bountyPayout
            );
            unchecked {
                ++i;
            }
        }
    }

    /**
     * @notice Clear the deployer address after bootstrap phase is complete
     * @dev Only callable by deployer. Prevents future bootstrap calls for defense-in-depth.
     *      Should be called by OrgDeployer at the end of org deployment.
     */
    function clearDeployer() external {
        Layout storage l = _layout();
        if (_msgSender() != l.deployer) revert NotDeployer();
        l.deployer = address(0);
    }

    /*──────── Task Logic ───────*/
    /**
     * @notice Create a task under `pid` with the given payout and optional bounty.
     * @dev Permission: CREATE on `pid` (hat-derived) or project manager / executor.
     * @param payout              Participation-token payout amount.
     * @param title               Raw UTF-8 title (validated for length).
     * @param metadataHash        IPFS CID; emitted in `TaskCreated`, not stored.
     * @param pid                 Project ID this task belongs to.
     * @param bountyToken         ERC-20 bounty token; `address(0)` for no bounty.
     * @param bountyPayout        Bounty amount in `bountyToken` units.
     * @param requiresApplication If true, claimants must submit an application first.
     * @param absoluteDeadline    Unix cutoff after which any claim is open to takeover (0 = none);
     *                            must be in the future when non-zero.
     * @param completionWindow    Per-claim submission window in seconds (0 = none). Each claimer's
     *                            deadline is set to `claimTime + completionWindow`.
     */
    function createTask(
        uint256 payout,
        bytes calldata title,
        bytes32 metadataHash,
        bytes32 pid,
        address bountyToken,
        uint256 bountyPayout,
        bool requiresApplication,
        uint48 absoluteDeadline,
        uint32 completionWindow
    ) external {
        _requireCanCreate(pid);
        uint48 id = _createTask(payout, title, metadataHash, pid, requiresApplication, bountyToken, bountyPayout);
        _setTaskDeadlines(id, _layout()._tasks[id], absoluteDeadline, completionWindow);
    }

    /**
     * @notice Create multiple tasks in a single project in one transaction.
     * @dev Permission is checked once for the whole batch; project existence and
     *      per-task validation still run inside `_createTask`. All-or-nothing:
     *      any failure reverts the entire call.
     * @param pid    Project ID all tasks will be created under.
     * @param tasks  Array of task configurations, in the order they should be created.
     * @return taskIds IDs of the newly-created tasks, in the same order as `tasks`.
     */
    function createTasksBatch(bytes32 pid, CreateTaskInput[] calldata tasks)
        external
        returns (uint256[] memory taskIds)
    {
        if (tasks.length == 0) revert EmptyBatch();
        _requireCanCreate(pid);

        Layout storage l = _layout();
        uint256 len = tasks.length;
        taskIds = new uint256[](len);

        for (uint256 i; i < len;) {
            CreateTaskInput calldata t = tasks[i];
            uint48 id = _createTask(
                t.payout, t.title, t.metadataHash, pid, t.requiresApplication, t.bountyToken, t.bountyPayout
            );
            taskIds[i] = id;
            _setTaskDeadlines(id, l._tasks[id], t.absoluteDeadline, t.completionWindow);
            unchecked {
                ++i;
            }
        }
    }

    function _createTask(
        uint256 payout,
        bytes calldata title,
        bytes32 metadataHash,
        bytes32 pid,
        bool requiresApplication,
        address bountyToken,
        uint256 bountyPayout
    ) internal returns (uint48 id) {
        Layout storage l = _layout();
        ValidationLib.requireValidTitle(title);
        _checkAward(l, payout);
        ValidationLib.requireValidBountyConfig(bountyToken, bountyPayout);

        Project storage p = l._projects[pid];
        if (!p.exists) revert NotFound();

        // Update participation token budget (PT cap: 0 = unlimited, since PT is minted)
        if (!l.approvedShareBudget[pid]) revert BudgetApprovalRequired();
        uint256 newSpent = p.spent + payout;
        if (newSpent > type(uint128).max || (p.cap != 0 && newSpent > p.cap)) revert BudgetLib.BudgetExceeded();
        p.spent = uint128(newSpent);

        // Check bounty budget (BudgetLib: cap 0 = DISABLED, must be explicitly enabled)
        if (bountyToken != address(0) && bountyPayout > 0) {
            BudgetLib.Budget storage bb = p.bountyBudgets[bountyToken];
            bb.addSpent(bountyPayout);
            _reserveBounty(l, pid, bountyToken, bountyPayout);
        }

        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        ++l.openTasks[pid];
        id = l.nextTaskId++;
        l._tasks[id] = Task({
            projectId: pid,
            payout: uint96(payout),
            claimer: address(0),
            bountyPayout: uint96(bountyPayout),
            requiresApplication: requiresApplication,
            status: Status.UNCLAIMED,
            bountyToken: bountyToken,
            absoluteDeadline: 0, // set via _setTaskDeadlines after creation (create paths only)
            completionWindow: 0,
            claimDeadline: 0
        });
        emit TaskCreated(id, pid, payout, bountyToken, bountyPayout, requiresApplication, title, metadataHash);
    }

    /**
     * @notice Update a task's payout, title, metadata, and bounty fields.
     * @dev Status gate: COMPLETED / CANCELLED always revert `BadStatus` — terminal states are
     *      immutable to avoid accounting drift (payouts have already been minted or refunded).
     *
     *      Permission gate (any non-terminal status):
     *      - Executor or project manager: always allowed.
     *      - Hat with `TaskPerm.EDIT_FULL`: allowed in any non-terminal status.
     *      - Hat with `TaskPerm.CREATE`: allowed only while the task is `UNCLAIMED`
     *        (preserves the original pre-claim editing path).
     *
     *      Post-claim edits silently change the claimer's payout / bounty expectation —
     *      the subgraph picks up the new values via the existing `TaskUpdated` event.
     *      Swapping `newBountyToken` to a token whose `bountyBudgets[token].cap` is zero
     *      (DISABLED) reverts via `BudgetLib.addSpent`; enable the new token's budget first
     *      with `setConfig(BOUNTY_CAP, ...)`.
     *
     *      Re-runs validation on the new values and adjusts both PT and bounty budgets.
     *
     *      Deadline fields: unlike the create paths, a past `newAbsoluteDeadline` is deliberately
     *      accepted here — it is the admin lever that opens an abandoned CLAIMED task to takeover
     *      (cancelTask is UNCLAIMED-only, so no other remedy exists, including for tasks claimed
     *      before v6). Changing `newCompletionWindow` while the task is claimed adjusts the
     *      current claim's deadline, preserving the original claim start where derivable.
     * @param id                  Task ID.
     * @param newPayout           New participation-token payout.
     * @param newTitle            New title.
     * @param newMetadataHash     New IPFS CID (emitted; not stored).
     * @param newBountyToken      New bounty token (or `address(0)` to clear).
     * @param newBountyPayout     New bounty amount.
     * @param newAbsoluteDeadline New unix cutoff (0 = none); past values allowed (see above).
     * @param newCompletionWindow New per-claim submission window in seconds (0 = none).
     */
    function updateTask(
        uint256 id,
        uint256 newPayout,
        bytes calldata newTitle,
        bytes32 newMetadataHash,
        address newBountyToken,
        uint256 newBountyPayout,
        uint48 newAbsoluteDeadline,
        uint32 newCompletionWindow
    ) external {
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status == Status.COMPLETED || t.status == Status.CANCELLED) revert BadStatus();

        bytes32 pid = t.projectId;
        address s = _msgSender();
        if (s != l.executor && !_isPM(pid, s)) {
            uint8 mask = _permMask(s, pid);
            bool canEditFull = TaskPerm.has(mask, TaskPerm.EDIT_FULL);
            bool canEditUnclaimed = t.status == Status.UNCLAIMED && TaskPerm.has(mask, TaskPerm.CREATE);
            if (!canEditFull && !canEditUnclaimed) revert Unauthorized();
        }

        ValidationLib.requireValidTitle(newTitle);
        _checkAward(l, newPayout);
        ValidationLib.requireValidBountyConfig(newBountyToken, newBountyPayout);

        Project storage p = l._projects[pid];

        // Update participation token budget
        // PT cap: 0 = unlimited (minted tokens)
        uint256 tentative = p.spent - t.payout + newPayout;
        if (!l.approvedShareBudget[pid]) revert BudgetApprovalRequired();
        if (tentative > type(uint128).max || (p.cap != 0 && tentative > p.cap)) revert BudgetLib.BudgetExceeded();
        p.spent = uint128(tentative);

        // Update bounty budgets
        if (t.bountyToken != address(0) && t.bountyPayout > 0) {
            BudgetLib.Budget storage oldB = p.bountyBudgets[t.bountyToken];
            oldB.subtractSpent(t.bountyPayout);
            _releaseBounty(l, pid, t.bountyToken, t.bountyPayout);
        }

        if (newBountyToken != address(0) && newBountyPayout > 0) {
            BudgetLib.Budget storage newB = p.bountyBudgets[newBountyToken];
            newB.addSpent(newBountyPayout);
            _reserveBounty(l, pid, newBountyToken, newBountyPayout);
        }

        // Update task
        t.payout = uint96(newPayout);
        t.bountyToken = newBountyToken;
        t.bountyPayout = uint96(newBountyPayout);

        emit TaskUpdated(id, newPayout, newBountyToken, newBountyPayout, newTitle, newMetadataHash);
        _updateTaskDeadlines(id, t, newAbsoluteDeadline, newCompletionWindow);
    }

    /**
     * @notice Update only a non-terminal task's title and metadata hash; payout and bounty fields
     *         are preserved verbatim.
     * @dev Status gate matches {updateTask}: COMPLETED / CANCELLED revert `BadStatus`.
     *
     *      Permission gate (any non-terminal status):
     *      - Executor or project manager: always allowed.
     *      - Hat with `TaskPerm.EDIT_META` or `TaskPerm.EDIT_FULL`: allowed in any non-terminal status.
     *      - Hat with `TaskPerm.CREATE`: allowed only while the task is `UNCLAIMED`
     *        (parity with the pre-claim editing path on {updateTask}).
     *
     *      No budget side effects — the on-chain payout / bountyToken / bountyPayout fields are
     *      re-emitted unchanged so subgraph consumers can index the metadata update via the
     *      existing `TaskUpdated` event.
     * @param id              Task ID.
     * @param newTitle        New title.
     * @param newMetadataHash New IPFS CID (emitted; not stored).
     */
    function updateTaskMetadata(uint256 id, bytes calldata newTitle, bytes32 newMetadataHash) external {
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status == Status.COMPLETED || t.status == Status.CANCELLED) revert BadStatus();

        bytes32 pid = t.projectId;
        address s = _msgSender();
        if (s != l.executor && !_isPM(pid, s)) {
            uint8 mask = _permMask(s, pid);
            bool canEditMeta = TaskPerm.has(mask, TaskPerm.EDIT_META) || TaskPerm.has(mask, TaskPerm.EDIT_FULL);
            bool canEditUnclaimed = t.status == Status.UNCLAIMED && TaskPerm.has(mask, TaskPerm.CREATE);
            if (!canEditMeta && !canEditUnclaimed) revert Unauthorized();
        }

        ValidationLib.requireValidTitle(newTitle);
        emit TaskUpdated(id, t.payout, t.bountyToken, t.bountyPayout, newTitle, newMetadataHash);
    }

    /**
     * @notice Claim an UNCLAIMED task — or take over a CLAIMED task whose claim has expired.
     * @dev Permission: CLAIM on the task's project. Reverts RequiresApplication for
     *      application-only tasks (use `applyForTask`).
     *
     *      Takeover (v6): if the task is CLAIMED and its claim has expired (per-claim deadline
     *      or absolute deadline passed), the claim is unprotected and any eligible caller may
     *      claim it directly — `TaskClaimExpired` is emitted for the ousted claimer, then the
     *      claim proceeds as normal with a fresh completion window. The expired claimer may
     *      re-claim their own task to refresh the window. SUBMITTED tasks are never
     *      takeover-able: delivered work must be reviewed (completed or rejected) first.
     *
     *      Giving a claim back voluntarily (no replacement claimer) is {unclaimTask}.
     * @param id Task ID.
     */
    function claimTask(uint256 id) external {
        _requireCanClaim(id);
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.requiresApplication) revert RequiresApplication();
        if (t.status == Status.CLAIMED) {
            if (!_claimExpired(t)) revert BadStatus();
            emit TaskClaimExpired(id, t.claimer, _msgSender());
        } else if (t.status != Status.UNCLAIMED) {
            revert BadStatus();
        }

        _requireBacked(l, t);
        t.status = Status.CLAIMED;
        t.claimer = _msgSender();
        emit TaskClaimed(id, _msgSender());
        _startClaimWindow(id, t);
    }

    /**
     * @notice Force-assign an UNCLAIMED task to `assignee`, bypassing the claim flow —
     *         or reassign a CLAIMED task whose claim has expired.
     * @dev Permission: ASSIGN on the task's project.
     *
     *      Takeover (v6): an expired claim (see {claimTask}) may be reassigned to anyone —
     *      including the same claimer, which acts as an explicit window refresh. Emits
     *      `TaskClaimExpired` for the ousted claimer before the new assignment.
     * @param id       Task ID.
     * @param assignee Address to record as the claimer.
     */
    function assignTask(uint256 id, address assignee) external {
        _requireCanAssign(_layout()._tasks[id].projectId);
        assignee.requireNonZeroAddress();
        Layout storage l = _layout();

        Task storage t = _task(l, id);
        if (t.status == Status.CLAIMED) {
            if (!_claimExpired(t)) revert BadStatus();
            emit TaskClaimExpired(id, t.claimer, assignee);
        } else if (t.status != Status.UNCLAIMED) {
            revert BadStatus();
        }

        _requireBacked(l, t);
        t.status = Status.CLAIMED;
        t.claimer = assignee;
        emit TaskAssigned(id, assignee, _msgSender());
        _startClaimWindow(id, t);
    }

    /**
     * @notice Release a CLAIMED task back to the pool: status returns to UNCLAIMED with no claimer.
     * @dev Permission: the claimer may always release (no mask check — an assignee never needs
     *      CLAIM, and hats get revoked mid-claim, so gating it would trap the very people this
     *      frees). Anyone else needs ASSIGN on the project (PM / executor bypass included) AND an
     *      expired claim — {assignTask}'s takeover gate with no new claimer named, so it grants no
     *      authority that did not already exist. Deadline-less tasks never expire; unstick those
     *      the documented way (`updateTask` with a past `absoluteDeadline`, then this).
     *
     *      CLAIMED only. SUBMITTED would let `completeTask` mint to `address(0)` (PT reverts),
     *      bricking the task — use `rejectTask` first. Budgets, application hashes and the
     *      applicant list are untouched: `spent` tracks task existence, and `cancelTask` (now
     *      reachable again) stays the only refund path. Note a claimer can release and re-claim to
     *      refresh their window; `absoluteDeadline` is the knob no re-claim can reset.
     * @param id Task ID.
     */
    function unclaimTask(uint256 id) external {
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status != Status.CLAIMED) revert BadStatus();

        address prev = t.claimer;
        address s = _msgSender();
        if (s != prev) {
            _requireCanAssign(t.projectId);
            if (!_claimExpired(t)) revert BadStatus();
        }

        t.status = Status.UNCLAIMED;
        t.claimer = address(0);
        emit TaskUnclaimed(id, prev, s);
        _clearClaimWindow(id, t);
    }

    /**
     * @notice Claimer submits their finished work for review.
     * @dev Caller must be the task's current claimer; task must be CLAIMED.
     *      `submissionHash` must be non-zero (typically an IPFS CID).
     * @param id              Task ID.
     * @param submissionHash  IPFS CID of the submission payload.
     */
    function submitTask(uint256 id, bytes32 submissionHash) external {
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status != Status.CLAIMED) revert BadStatus();
        if (t.claimer != _msgSender()) revert NotClaimer();
        if (submissionHash == bytes32(0)) revert ValidationLib.InvalidString();

        t.status = Status.SUBMITTED;
        emit TaskSubmitted(id, submissionHash);
    }

    /**
     * @notice Approve a SUBMITTED task: mint participation tokens to the claimer and
     *         transfer the bounty (if any).
     * @dev Permission: REVIEW on the project. If the caller is the claimer themself,
     *      a project manager needs a different reviewer; other members require explicit SELF_REVIEW.
     * @param id Task ID.
     */
    function completeTask(uint256 id) external {
        Layout storage l = _layout();
        bytes32 pid = l._tasks[id].projectId;
        _checkPerm(pid, TaskPerm.REVIEW);
        Task storage t = _task(l, id);
        if (t.status != Status.SUBMITTED) revert BadStatus();

        // Manager-linked awards require an independent reviewer.
        address sender = _msgSender();
        if (!l.approvedShareBudget[pid] || !l._projects[pid].exists) revert BudgetApprovalRequired();
        if (t.claimer == sender && sender != l.executor) {
            if (_isPM(pid, sender)) revert SelfReviewNotAllowed();
            if (!TaskPerm.has(_permMask(sender, pid), TaskPerm.SELF_REVIEW)) {
                revert SelfReviewNotAllowed();
            }
        }

        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        --l.openTasks[pid];
        t.status = Status.COMPLETED;
        l.token.mint(t.claimer, uint256(t.payout));

        // Transfer bounty token if set
        if (t.bountyToken != address(0) && t.bountyPayout > 0) {
            if (!l.approvedBountyBudget[pid][t.bountyToken]) revert BudgetApprovalRequired();
            _requireBacked(l, t);
            _releaseBounty(l, pid, t.bountyToken, t.bountyPayout);
            _setFunding(l, pid, t.bountyToken, l.projectFunding[pid][t.bountyToken] - t.bountyPayout);
            IERC20(t.bountyToken).safeTransfer(t.claimer, uint256(t.bountyPayout));
            if (IERC20(t.bountyToken).balanceOf(address(this)) < l.requiredBacking[t.bountyToken]) {
                revert BudgetLib.BudgetExceeded();
            }
        }

        emit TaskCompleted(id, _msgSender());
    }

    /**
     * @notice Reject a SUBMITTED task. Task reverts to CLAIMED so the claimer can resubmit.
     * @dev Permission: REVIEW on the project. `rejectionHash` must be non-zero (IPFS CID of feedback).
     *      If the task has a completion window, the claimer's deadline restarts from now —
     *      rejection means "revise and resubmit", so the rework gets a fresh window. A passed
     *      absolute deadline still leaves the claim open to takeover (lenient model).
     * @param id             Task ID.
     * @param rejectionHash  IPFS CID of the rejection reasoning.
     */
    function rejectTask(uint256 id, bytes32 rejectionHash) external {
        Layout storage l = _layout();
        _checkPerm(l._tasks[id].projectId, TaskPerm.REVIEW);
        Task storage t = _task(l, id);
        if (t.status != Status.SUBMITTED) revert BadStatus();
        if (rejectionHash == bytes32(0)) revert ValidationLib.InvalidString();

        t.status = Status.CLAIMED;
        emit TaskRejected(id, _msgSender(), rejectionHash);
        _startClaimWindow(id, t);
    }

    /**
     * @notice Cancel an UNCLAIMED task and roll back its PT/bounty budget reservations.
     * @dev Permission: CREATE on the task's project. The applicant list is cleared. Reachable
     *      for a task that was previously claimed once it has been released via {unclaimTask} —
     *      the reservation was never refunded while it was held, so this stays the one and only
     *      place a task's budget is given back.
     * @param id Task ID.
     */
    function cancelTask(uint256 id) external {
        _requireCanCreate(_layout()._tasks[id].projectId);
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status != Status.UNCLAIMED) revert BadStatus();

        Project storage p = l._projects[t.projectId];
        if (p.spent < t.payout) revert BudgetLib.SpentUnderflow();
        unchecked {
            p.spent -= t.payout;
        }

        // Roll back bounty budget if applicable
        if (t.bountyToken != address(0) && t.bountyPayout > 0) {
            BudgetLib.Budget storage bb = p.bountyBudgets[t.bountyToken];
            bb.subtractSpent(t.bountyPayout);
            _releaseBounty(l, t.projectId, t.bountyToken, t.bountyPayout);
        }

        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        --l.openTasks[t.projectId];
        t.status = Status.CANCELLED;
        t.claimer = address(0);

        // Drop the applicant list. The per-applicant hashes in `taskApplications` are left in
        // place (they are never deleted anywhere) — the task is terminal, so nothing reads them.
        delete l.taskApplicants[id];

        emit TaskCancelled(id, _msgSender());
    }

    /*──────── Application System ─────*/
    /**
     * @notice Apply to claim a task that requires applications.
     * @dev Permission: CLAIM on the task's project. Reverts AlreadyApplied if the
     *      caller already submitted an application for this task.
     *      Takeover (v6): applications are also accepted while the task is CLAIMED with an
     *      expired claim — otherwise application-gated tasks could only be taken over by the
     *      original applicant pool. Approval (or assignment) still performs the takeover.
     * @param id              Task ID to apply for.
     * @param applicationHash IPFS CID of the application/submission payload.
     */
    function applyForTask(uint256 id, bytes32 applicationHash) external {
        _requireBacked(_layout(), _layout()._tasks[id]);
        _requireCanClaim(id);
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status != Status.UNCLAIMED && !(t.status == Status.CLAIMED && _claimExpired(t))) revert BadStatus();
        ValidationLib.requireValidApplicationHash(applicationHash);
        if (!t.requiresApplication) revert NoApplicationRequired();

        address applicant = _msgSender();

        // Check if user has already applied
        if (l.taskApplications[id][applicant] != bytes32(0)) revert AlreadyApplied();

        // Add applicant to the list
        l.taskApplicants[id].push(applicant);
        l.taskApplications[id][applicant] = applicationHash;

        emit TaskApplicationSubmitted(id, applicant, applicationHash);
    }

    /**
     * @notice Approve a pending application: the task moves to CLAIMED for `applicant`
     *         and the remaining applicants are dropped.
     * @dev Permission: ASSIGN on the task's project.
     *      Takeover (v6): an expired claim (see {claimTask}) may be handed to any past or new
     *      applicant — application hashes persist, so the original applicant pool (including
     *      the ousted claimer) stays approvable. Emits `TaskClaimExpired` before the approval.
     * @param id        Task ID.
     * @param applicant Address of the applicant to approve.
     */
    function approveApplication(uint256 id, address applicant) external {
        _requireCanAssign(_layout()._tasks[id].projectId);
        Layout storage l = _layout();
        Task storage t = _task(l, id);
        if (t.status == Status.CLAIMED) {
            if (!_claimExpired(t)) revert BadStatus();
            emit TaskClaimExpired(id, t.claimer, applicant);
        } else if (t.status != Status.UNCLAIMED) {
            revert BadStatus();
        }
        if (l.taskApplications[id][applicant] == bytes32(0)) revert NotApplicant();

        _requireBacked(l, t);
        t.status = Status.CLAIMED;
        t.claimer = applicant;
        delete l.taskApplicants[id];
        emit TaskApplicationApproved(id, applicant, _msgSender());
        _startClaimWindow(id, t);
    }

    /**
     * @notice Create a task and assign it to `assignee` in a single transaction.
     * @dev Permission: caller must hold both CREATE and ASSIGN on `pid`, or be a project
     *      manager / executor. The task is created in CLAIMED state with the assignee as claimer.
     * @param payout              Participation-token payout.
     * @param title               Raw UTF-8 task title.
     * @param metadataHash        IPFS CID; emitted, not stored.
     * @param pid                 Project ID.
     * @param assignee            Address to assign the task to.
     * @param bountyToken         ERC-20 bounty token (or `address(0)` for none).
     * @param bountyPayout        Bounty amount in `bountyToken` units.
     * @param requiresApplication Recorded on the task even though it's already claimed.
     * @param absoluteDeadline    Unix cutoff after which the claim is open to takeover (0 = none);
     *                            must be in the future when non-zero.
     * @param completionWindow    Per-claim submission window in seconds (0 = none). The assignee's
     *                            deadline starts at assignment: `now + completionWindow`.
     * @return taskId             ID of the created task.
     */
    function createAndAssignTask(
        uint256 payout,
        bytes calldata title,
        bytes32 metadataHash,
        bytes32 pid,
        address assignee,
        address bountyToken,
        uint256 bountyPayout,
        bool requiresApplication,
        uint48 absoluteDeadline,
        uint32 completionWindow
    ) external returns (uint256 taskId) {
        taskId = _createAndAssignTask(
            payout, title, metadataHash, pid, assignee, requiresApplication, bountyToken, bountyPayout
        );
        Task storage t = _layout()._tasks[taskId];
        _setTaskDeadlines(taskId, t, absoluteDeadline, completionWindow);
        _startClaimWindow(taskId, t);
    }

    function _createAndAssignTask(
        uint256 payout,
        bytes calldata title,
        bytes32 metadataHash,
        bytes32 pid,
        address assignee,
        bool requiresApplication,
        address bountyToken,
        uint256 bountyPayout
    ) internal returns (uint256 taskId) {
        assignee.requireNonZeroAddress();

        Layout storage l = _layout();
        address sender = _msgSender();

        // Check permissions - user must have both CREATE and ASSIGN permissions, or be a project manager
        uint8 userPerms = _permMask(sender, pid);
        bool hasCreateAndAssign = TaskPerm.has(userPerms, TaskPerm.CREATE) && TaskPerm.has(userPerms, TaskPerm.ASSIGN);
        if (!hasCreateAndAssign && !_isPM(pid, sender)) {
            revert Unauthorized();
        }

        // Validation
        ValidationLib.requireValidTitle(title);
        _checkAward(l, payout);
        ValidationLib.requireValidBountyConfig(bountyToken, bountyPayout);

        Project storage p = l._projects[pid];
        if (!p.exists) revert NotFound();

        // PT cap: 0 = unlimited (minted tokens)
        if (!l.approvedShareBudget[pid]) revert BudgetApprovalRequired();
        uint256 newSpent = p.spent + payout;
        if (newSpent > type(uint128).max || (p.cap != 0 && newSpent > p.cap)) revert BudgetLib.BudgetExceeded();
        p.spent = uint128(newSpent);

        // Check bounty budget (BudgetLib: cap 0 = DISABLED, must be explicitly enabled)
        if (bountyToken != address(0) && bountyPayout > 0) {
            BudgetLib.Budget storage bb = p.bountyBudgets[bountyToken];
            bb.addSpent(bountyPayout);
            _reserveBounty(l, pid, bountyToken, bountyPayout);
        }

        // Create and assign task in one go
        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        ++l.openTasks[pid];
        taskId = l.nextTaskId++;
        l._tasks[taskId] = Task({
            projectId: pid,
            payout: uint96(payout),
            claimer: assignee,
            bountyPayout: uint96(bountyPayout),
            requiresApplication: requiresApplication,
            status: Status.CLAIMED,
            bountyToken: bountyToken,
            absoluteDeadline: 0, // set via _setTaskDeadlines / _startClaimWindow by the caller
            completionWindow: 0,
            claimDeadline: 0
        });

        // Emit events
        emit TaskCreated(taskId, pid, payout, bountyToken, bountyPayout, requiresApplication, title, metadataHash);
        emit TaskAssigned(taskId, assignee, sender);
    }

    /*──────── Deadline Logic (v6) ─────*/
    /**
     * @dev True iff a CLAIMED task's claim protection has lapsed: its per-claim deadline or
     *      absolute deadline (when set) is strictly in the past. The deadline second itself is
     *      still protected (`>` not `>=`). Enforcement is lenient — expiry never blocks the
     *      claimer's `submitTask`; it only allows someone else to take the claim over.
     *      Callers gate on `status == CLAIMED` before consulting this.
     */
    function _claimExpired(Task storage t) internal view returns (bool) {
        uint48 cd = t.claimDeadline;
        if (cd != 0 && block.timestamp > cd) return true;
        uint48 ad = t.absoluteDeadline;
        return ad != 0 && block.timestamp > ad;
    }

    /**
     * @dev Create-path deadline init. No-op (no write, no event) when both values are zero so
     *      deadline-less tasks cost exactly what they did pre-v6. Reverts InvalidDeadline for a
     *      non-zero absolute deadline that is not in the future — born-expired tasks are a footgun.
     */
    function _setTaskDeadlines(uint256 id, Task storage t, uint48 absoluteDeadline, uint32 completionWindow) internal {
        if (absoluteDeadline == 0 && completionWindow == 0) return;
        if (absoluteDeadline != 0 && absoluteDeadline <= block.timestamp) revert InvalidDeadline();
        t.absoluteDeadline = absoluteDeadline;
        t.completionWindow = completionWindow;
        emit TaskDeadlinesSet(id, absoluteDeadline, completionWindow);
    }

    /**
     * @dev Update-path deadline write plus in-flight claim-window adjustment. A past
     *      `newAbsoluteDeadline` is deliberately accepted (see {updateTask}). Window changes
     *      while the task is claimed adjust the current claim's deadline preserving the original
     *      claim start (`claimDeadline - oldWindow + newWindow`); a task claimed while windowless
     *      gets `now + newWindow`; clearing the window clears the claim deadline.
     */
    function _updateTaskDeadlines(uint256 id, Task storage t, uint48 newAbsoluteDeadline, uint32 newCompletionWindow)
        internal
    {
        uint32 oldWindow = t.completionWindow;
        if (t.absoluteDeadline != newAbsoluteDeadline || oldWindow != newCompletionWindow) {
            t.absoluteDeadline = newAbsoluteDeadline;
            t.completionWindow = newCompletionWindow;
            emit TaskDeadlinesSet(id, newAbsoluteDeadline, newCompletionWindow);
        }
        // claimer != 0 ⟺ status ∈ {CLAIMED, SUBMITTED} here (terminal states revert in updateTask)
        if (t.claimer != address(0) && oldWindow != newCompletionWindow) {
            uint48 cd = t.claimDeadline;
            uint48 newClaimDeadline;
            if (newCompletionWindow == 0) {
                newClaimDeadline = 0;
            } else if (cd == 0) {
                newClaimDeadline = uint48(block.timestamp) + newCompletionWindow;
            } else {
                // cd was claimStart + oldWindow, so this preserves the original claim start.
                newClaimDeadline = uint48(uint256(cd) - oldWindow + newCompletionWindow);
            }
            if (newClaimDeadline != cd) {
                t.claimDeadline = newClaimDeadline;
                emit TaskClaimDeadlineSet(id, newClaimDeadline);
            }
        }
    }

    /**
     * @dev (Re)start the per-claim submission window for the task's current claimer:
     *      `claimDeadline = now + completionWindow`, or 0 when no window is configured.
     *      Called on claim, assignment, application approval, and rejection (fresh window for
     *      rework). Emits only when the stored value changes.
     */
    function _startClaimWindow(uint256 id, Task storage t) internal {
        uint32 window = t.completionWindow;
        uint48 newClaimDeadline = window == 0 ? 0 : uint48(block.timestamp) + window;
        if (newClaimDeadline != t.claimDeadline) {
            t.claimDeadline = newClaimDeadline;
            emit TaskClaimDeadlineSet(id, newClaimDeadline);
        }
    }

    /**
     * @dev Clear the per-claim window when a task returns to the pool ({unclaimTask}), emit-on-
     *      change like {_startClaimWindow}. Not that helper: it would set `now + completionWindow`
     *      on a claimer-less task. Task-level deadline config is untouched and re-derived on the
     *      next claim.
     */
    function _clearClaimWindow(uint256 id, Task storage t) internal {
        if (t.claimDeadline != 0) {
            t.claimDeadline = 0;
            emit TaskClaimDeadlineSet(id, 0);
        }
    }

    /*──────── Config Setter (Optimized) ─────── */
    /**
     * @notice Per-key setter for every mutable, non-project-creation parameter.
     * @dev Single entry point with per-branch permission gating. The `key` selects
     *      the operation and `value` is its ABI-encoded payload. Permission column
     *      lists who may call each variant:
     *      - `EXECUTOR` (executor): `abi.encode(address newExecutor)` — rotate the executor.
     *      - `CREATOR_HAT_ALLOWED` (executor): `abi.encode(uint256 hatId, bool allowed)` — add/remove creator hat.
     *      - `ROLE_PERM` and `PROJECT_ROLE_PERM` are retired and always revert.
     *      - `ORGANIZER_HAT_ALLOWED` (executor): `abi.encode(uint256 hatId, bool allowed)` — add/remove folder organizer hat.
     *      - `BOUNTY_CAP` (executor OR `TaskPerm.BUDGET` hat): `abi.encode(bytes32 pid, address token, uint256 newCap)` — set per-project bounty cap.
     *      - `PROJECT_MANAGER` (executor): `abi.encode(bytes32 pid, address mgr, bool isManager)` — toggle PM.
     *      - `PROJECT_CAP` (executor OR `TaskPerm.BUDGET` hat): `abi.encode(bytes32 pid, uint256 newCap)` — change PT cap.
     *      Global and project permissions are configured on MembershipAuthority via TM_PERMS.
     * @param key   Which configuration field to mutate.
     * @param value ABI-encoded payload matching the variant above.
     */
    function setConfig(ConfigKey key, bytes calldata value) external {
        Layout storage l = _layout();

        if (key == ConfigKey.EXECUTOR) {
            _requireExecutor();
            address newExecutor = abi.decode(value, (address));
            newExecutor.requireNonZeroAddress();
            l.executor = newExecutor;
            emit ExecutorUpdated(newExecutor);
            return;
        }

        if (key == ConfigKey.CREATOR_HAT_ALLOWED) {
            _requireExecutor();
            (uint256 hat, bool allowed) = abi.decode(value, (uint256, bool));
            SubjectSet.set(l.creatorHatIds, hat, allowed);
            emit HatSet(HatType.CREATOR, hat, allowed);
            return;
        }

        if (key == ConfigKey.ROLE_PERM || key == ConfigKey.PROJECT_ROLE_PERM) revert LegacyConfigRemoved();

        if (key == ConfigKey.ORGANIZER_HAT_ALLOWED) {
            _requireExecutor();
            (uint256 hat, bool allowed) = abi.decode(value, (uint256, bool));
            SubjectSet.set(l.organizerHatIds, hat, allowed);
            emit OrganizerHatAllowed(hat, allowed);
            return;
        }

        // Project-related configs - consolidate common logic
        bytes32 pid;
        if (key == ConfigKey.BOUNTY_CAP || key == ConfigKey.PROJECT_MANAGER || key == ConfigKey.PROJECT_CAP) {
            pid = abi.decode(value, (bytes32));
            Project storage p = l._projects[pid];
            if (!p.exists) revert NotFound();

            if (key == ConfigKey.BOUNTY_CAP) {
                _requireBudgetEditor(pid);
                (, address token, uint256 newCap) = abi.decode(value, (bytes32, address, uint256));
                token.requireNonZeroAddress();
                ValidationLib.requireValidCapAmount(newCap);
                BudgetLib.Budget storage b = p.bountyBudgets[token];
                ValidationLib.requireValidCap(newCap, b.spent);
                uint256 oldCap = b.cap;
                l.approvedBountyBudget[pid][token] = true;
                b.cap = uint128(newCap);
                emit BountyCapSet(pid, token, oldCap, newCap);
            } else if (key == ConfigKey.PROJECT_MANAGER) {
                _requireExecutor();
                (, address mgr, bool isManager) = abi.decode(value, (bytes32, address, bool));
                mgr.requireNonZeroAddress();
                p.managers[mgr] = isManager;
                emit ProjectManagerUpdated(pid, mgr, isManager);
            } else if (key == ConfigKey.PROJECT_CAP) {
                _requireBudgetEditor(pid);
                (, uint256 newCap) = abi.decode(value, (bytes32, uint256));
                ValidationLib.requireValidCapAmount(newCap);
                ValidationLib.requireValidCap(newCap, p.spent);
                uint256 old = p.cap;
                l.approvedShareBudget[pid] = true;
                p.cap = uint128(newCap);
                emit ProjectCapUpdated(pid, old, newCap);
            }
        }
    }

    /// @notice Set the org's nonzero MembershipAuthority. Governance-only; no legacy rollback.
    function setMembershipAuthority(address authority) external {
        _requireExecutor();
        if (authority == address(0)) revert ValidationLib.ZeroAddress();
        _layout().membershipAuthority = authority;
        emit MembershipAuthoritySet(authority);
    }

    /// @notice Rebuild open-task counts and bounty liabilities after an implementation upgrade.
    /// Each call scans at most limit tasks. Creation, cancellation and settlement resume when the scan completes.
    function reconcileBountyReserves(uint48 limit) external {
        Layout storage l = _layout();
        if (l.bountyAccountingReady) return;
        uint48 end = l.bountyMigrationEnd;
        if (end == 0) l.bountyMigrationEnd = end = l.nextTaskId;
        uint48 cursor = l.bountyMigrationCursor;
        uint48 stop = cursor + (limit > end - cursor ? end - cursor : limit);
        while (cursor < stop) {
            Task storage t = l._tasks[cursor++];
            if (t.status != Status.COMPLETED && t.status != Status.CANCELLED && l._projects[t.projectId].exists) {
                if (t.bountyPayout != 0) {
                    _setReserved(
                        l, t.projectId, t.bountyToken, l.projectReserved[t.projectId][t.bountyToken] + t.bountyPayout
                    );
                }
                ++l.openTasks[t.projectId];
            }
        }
        l.bountyMigrationCursor = cursor;
        if (cursor == end) l.bountyAccountingReady = true;
        emit BountyAccountingReconciled(cursor, l.bountyAccountingReady);
    }

    function bountyReserves(address token) external view returns (uint256 reserved, bool reconciled) {
        Layout storage l = _layout();
        return (l.bountyReserved[token], l.bountyAccountingReady);
    }

    /// @notice Allocate deposited treasury tokens to one project. Open commitments cannot be withdrawn.
    function setProjectBountyFunding(bytes32 pid, address token, uint256 amount) external {
        _requireExecutor();
        Layout storage l = _layout();
        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        if (!l._projects[pid].exists || !l.approvedBountyBudget[pid][token]) revert BudgetApprovalRequired();
        if (amount < l.projectReserved[pid][token]) revert BudgetLib.BudgetExceeded();
        uint256 previous = l.projectFunding[pid][token];
        _setFunding(l, pid, token, amount);
        // A shortfall can be cured by releasing unused allocations. Any increase needs full backing.
        if (amount > previous && IERC20(token).balanceOf(address(this)) < l.requiredBacking[token]) {
            revert BudgetLib.BudgetExceeded();
        }
    }

    function projectBountyFunding(bytes32 pid, address token)
        external
        view
        returns (uint256 allocated, uint256 committed, uint256 allProjectsAllocated)
    {
        Layout storage l = _layout();
        return (l.projectFunding[pid][token], l.projectReserved[pid][token], l.totalFunding[token]);
    }

    function _setFunding(Layout storage l, bytes32 pid, address token, uint256 amount) private {
        uint256 prior = l.projectFunding[pid][token];
        if (prior == 0 && amount > 0) ++l.fundedTokens[pid];
        if (prior > 0 && amount == 0) --l.fundedTokens[pid];
        uint256 committed = l.projectReserved[pid][token];
        l.requiredBacking[token] = l.requiredBacking[token] - Math.max(prior, committed) + Math.max(amount, committed);
        l.projectFunding[pid][token] = amount;
        l.totalFunding[token] = l.totalFunding[token] - prior + amount;
        emit ProjectBountyFundingSet(pid, token, amount);
    }

    function _requireBacked(Layout storage l, Task storage t) private view {
        if (t.bountyPayout == 0) return;
        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        if (
            !l.approvedBountyBudget[t.projectId][t.bountyToken]
                || l.projectFunding[t.projectId][t.bountyToken] < l.projectReserved[t.projectId][t.bountyToken]
                || IERC20(t.bountyToken).balanceOf(address(this)) < l.requiredBacking[t.bountyToken]
        ) {
            revert BudgetLib.BudgetExceeded();
        }
    }

    function _checkAward(Layout storage l, uint256 payout) private view {
        ValidationLib.requireValidPayout96(payout);
        (, uint256 maxAward,) = l.token.issuanceLimits();
        if (payout > maxAward) revert BudgetLib.BudgetExceeded();
    }

    function _reserveBounty(Layout storage l, bytes32 pid, address token, uint256 amount) private {
        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        if (!l.approvedBountyBudget[pid][token]) revert BudgetApprovalRequired();
        uint256 committed = l.projectReserved[pid][token] + amount;
        // Deployment can stage initial tasks before the fresh treasury receives funds.
        // All ordinary issuance and claim paths require the project allocation to cover them.
        if (
            _msgSender() != l.deployer
                && (committed > l.projectFunding[pid][token]
                    || IERC20(token).balanceOf(address(this)) < l.requiredBacking[token])
        ) revert BudgetLib.BudgetExceeded();
        _setReserved(l, pid, token, committed);
    }

    function _releaseBounty(Layout storage l, bytes32 pid, address token, uint256 amount) private {
        if (!l.bountyAccountingReady) revert BountyAccountingPending();
        _setReserved(l, pid, token, l.projectReserved[pid][token] - amount);
    }

    function _setReserved(Layout storage l, bytes32 pid, address token, uint256 amount) private {
        uint256 prior = l.projectReserved[pid][token];
        uint256 funded = l.projectFunding[pid][token];
        l.requiredBacking[token] = l.requiredBacking[token] - Math.max(prior, funded) + Math.max(amount, funded);
        l.projectReserved[pid][token] = amount;
        l.bountyReserved[token] = l.bountyReserved[token] - prior + amount;
    }

    /*──────── Folders ─────────*/
    /**
     * @notice Update the IPFS root pointing to this org's folder tree.
     * @dev Folder structure (names, parents, ordering, project assignments) lives
     *      off-chain in IPFS as JSON. Only the root hash is on-chain. Callers must
     *      pass the current root they observed off-chain; if the on-chain root has
     *      moved on (another organizer published first), the call reverts. The UI
     *      should then re-pin and retry against the new root.
     *
     *      Permission: executor OR any wearer of an `organizerHatIds` hat.
     *      Creator hats deliberately do NOT inherit this power — creators are
     *      widely distributed and silent reparenting of the folder tree is a
     *      footgun. To grant a creator reorganize rights, add the creator's hat
     *      to `organizerHatIds` via `setConfig(ORGANIZER_HAT_ALLOWED, ...)`.
     *
     * @param expectedCurrentRoot The root the caller believes is current (CAS guard).
     * @param newRoot             The new IPFS root hash to publish (bytes32(0) clears).
     */
    function setFolders(bytes32 expectedCurrentRoot, bytes32 newRoot) external {
        _requireOrganizer();
        Layout storage l = _layout();
        bytes32 current = l.foldersRoot;
        if (current != expectedCurrentRoot) revert FoldersRootStale(expectedCurrentRoot, current);
        l.foldersRoot = newRoot;
        emit FoldersUpdated(newRoot, current, _msgSender());
    }
    /*──────── Internal Perm helpers ─────*/

    function _permMask(address user, bytes32 pid) internal view returns (uint8) {
        // Project zero is context one; context zero remains the authority's global row.
        return uint8(
            IMembershipAuthority(_layout().membershipAuthority)
                .hasPerm(user, AccessV2PermKeys.TM_PERMS, bytes32(uint256(pid) + 1))
        );
    }

    function _isPM(bytes32 pid, address who) internal view returns (bool) {
        Layout storage l = _layout();
        return (who == l.executor) || l._projects[pid].managers[who];
    }

    function _checkPerm(bytes32 pid, uint8 flag) internal view {
        address s = _msgSender();
        if (!TaskPerm.has(_permMask(s, pid), flag) && !_isPM(pid, s)) revert Unauthorized();
    }

    /// @dev Stricter than `_checkPerm`: no project-manager bypass. Only Executor
    /// or a member granted `TaskPerm.BUDGET` by the authority may resize project caps.
    function _requireBudgetEditor(bytes32 pid) internal view {
        address s = _msgSender();
        if (s == _layout().executor) return;
        if (!TaskPerm.has(_permMask(s, pid), TaskPerm.BUDGET)) revert Unauthorized();
    }

    /*──────── Internal Helper Functions ─────────── */
    /// @dev Creator IDs are authority subjects, including adopted historical IDs.
    function _hasCreatorHat(address user) internal view returns (bool) {
        Layout storage l = _layout();
        address a = l.membershipAuthority;
        return _authorityHoldsAny(a, l.creatorHatIds, user);
    }

    /// @dev True iff `user` is an active member of any subject ID
    ///      in `subjectIds` per the authority. Membership = accepted && eligible (authority-computed).
    function _authorityHoldsAny(address authority, uint256[] storage subjectIds, address user)
        internal
        view
        returns (bool)
    {
        uint256 len = subjectIds.length;
        for (uint256 i; i < len;) {
            if (IMembershipAuthority(authority).isMember(subjectIds[i], user)) return true;
            unchecked {
                ++i;
            }
        }
        return false;
    }

    /*──────── Utils / View ────*/
    function _task(Layout storage l, uint256 id) private view returns (Task storage t) {
        if (id >= l.nextTaskId) revert NotFound();
        t = l._tasks[id];
    }

    /*──────── Minimal External Getters for Lens ─────── */
    /**
     * @notice Read-only dispatcher used by `TaskManagerLens` to surface storage fields
     *         without bloating the proxy ABI.
     * @dev Variants:
     *      - `1` → Task: `d = abi.encode(uint256 id)` → `(bytes32 projectId, uint96 payout, address claimer, uint96 bountyPayout, bool requiresApplication, Status status, address bountyToken, uint48 absoluteDeadline, uint32 completionWindow, uint48 claimDeadline)`.
     *             Deadline fields appended in v6 — `abi.decode` of the old 7-field tuple still works (trailing words are ignored for static tuples).
     *      - `2` → Project: `d = abi.encode(bytes32 pid)` → `(uint128 cap, uint128 spent, bool exists)`.
     *      - `3` → Hats contract: `d = ""` → `(address hats)`.
     *      - `4` → Executor: `d = ""` → `(address executor)`.
     *      - `5` → Creator hats: `d = ""` → `(uint256[] hatIds)`.
     *      - `6` → Permission hats enumeration: `d = ""` → `(uint256[] hatIds)`.
     *      - `7` → Task applicants: `d = abi.encode(uint256 id)` → `(address[] applicants)`.
     *      - `8` → One applicant's hash: `d = abi.encode(uint256 id, address applicant)` → `(bytes32 hash)`.
     *      - `9` → Bounty budget: `d = abi.encode(bytes32 pid, address token)` → `(uint128 cap, uint128 spent)`.
     *      - `10` → Folders root: `d = ""` → `(bytes32 foldersRoot)`.
     *      - `11` → Organizer hats: `d = ""` → `(uint256[] hatIds)`.
     *      - `12` → MembershipAuthority pointer: `d = ""` → `(address membershipAuthority)`.
     * @param t Variant selector.
     * @param d ABI-encoded variant payload (see above).
     * @return ABI-encoded result whose shape depends on `t`.
     */
    function getLensData(uint8 t, bytes calldata d) external view returns (bytes memory) {
        Layout storage l = _layout();
        if (t == 1) {
            // Task
            uint256 id = abi.decode(d, (uint256));
            if (id >= l.nextTaskId) revert NotFound();
            Task storage task = l._tasks[id];
            return abi.encode(
                task.projectId,
                task.payout,
                task.claimer,
                task.bountyPayout,
                task.requiresApplication,
                task.status,
                task.bountyToken,
                task.absoluteDeadline,
                task.completionWindow,
                task.claimDeadline
            );
        } else if (t == 2) {
            // Project
            bytes32 pid = abi.decode(d, (bytes32));
            Project storage p = l._projects[pid];
            if (!p.exists) revert NotFound();
            return abi.encode(p.cap, p.spent, p.exists);
        } else if (t == 3) {
            // Hats
            return abi.encode(address(l.hats));
        } else if (t == 4) {
            // Executor
            return abi.encode(l.executor);
        } else if (t == 5) {
            // CreatorHats
            return abi.encode(l.creatorHatIds);
        } else if (t == 6) {
            // PermissionHats
            return abi.encode(l.permissionHatIds);
        } else if (t == 7) {
            // TaskApplicants
            uint256 id = abi.decode(d, (uint256));
            return abi.encode(l.taskApplicants[id]);
        } else if (t == 8) {
            // TaskApplication
            (uint256 id, address applicant) = abi.decode(d, (uint256, address));
            return abi.encode(l.taskApplications[id][applicant]);
        } else if (t == 9) {
            // BountyBudget
            (bytes32 pid, address token) = abi.decode(d, (bytes32, address));
            Project storage p = l._projects[pid];
            if (!p.exists) revert NotFound();
            BudgetLib.Budget storage b = p.bountyBudgets[token];
            return abi.encode(b.cap, b.spent);
        } else if (t == 10) {
            // FoldersRoot
            return abi.encode(l.foldersRoot);
        } else if (t == 11) {
            // OrganizerHats
            return abi.encode(l.organizerHatIds);
        } else if (t == 12) {
            // MembershipAuthority (zero means inactive)
            return abi.encode(l.membershipAuthority);
        }
        revert NotFound();
    }
}
