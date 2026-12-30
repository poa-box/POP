// SPDX‑License‑Identifier: MIT
pragma solidity ^0.8.20;

/* OpenZeppelin v5.3 Upgradeables */
import {Initializable} from "@openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "@openzeppelin-contracts-upgradeable/contracts/access/OwnableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {
    ReentrancyGuardUpgradeable
} from "@openzeppelin-contracts-upgradeable/contracts/utils/ReentrancyGuardUpgradeable.sol";
import {IMembershipAuthority} from "./interfaces/IMembershipAuthority.sol";
import {IHats} from "@hats-protocol/src/Interfaces/IHats.sol";
import {SwitchableBeacon} from "./SwitchableBeacon.sol";

interface IExecutor {
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    function execute(uint256 proposalId, Call[] calldata batch) external;
}

interface IParticipationTokenConfig {
    function setIssuanceLimits(uint256 epochCap, uint256 delegatedAwardCap) external;
    function setTaskManager(address taskManager) external;
    function setEducationHub(address educationHub) external;
}

interface IEducationRewardPolicy {
    function setCreatorRewardCap(uint128 cap) external;
}

/**
 * @title Executor
 * @notice Batch‑executor behind an UpgradeableBeacon.
 *         Exactly **one** governor address is authorised to trigger `execute`.
 */
contract Executor is Initializable, OwnableUpgradeable, PausableUpgradeable, ReentrancyGuardUpgradeable, IExecutor {
    /* ─────────── Errors ─────────── */
    error UnauthorizedCaller();
    error InvalidRewardPolicy();
    error CallFailed(uint256 index, bytes lowLevelData);
    error EmptyBatch();
    error TooManyCalls();
    error TooManyHats();
    error TargetSelf();
    error ZeroAddress();
    error TimelockNotExpired();
    error SweepFailed();
    error ContractRequired();
    error UnexpectedReturn(uint256 index);
    error ReturnDataTooLarge(uint256 index);
    error UnexpectedPendingCaller();
    error RecoveryTooEarly();

    /* ─────────── Constants ─────────── */
    uint8 public constant MAX_CALLS_PER_BATCH = 20;
    uint8 public constant MAX_HATS_PER_MINT = 20;
    uint256 public constant MAX_RETURN_BYTES = 1024;
    uint256 public constant MAX_PAUSE = 2 days;
    uint256 public constant CALLER_CHANGE_DELAY = 2 days;

    enum CallMode {
        Write,
        Read,
        DynamicWrite
    }

    /* ─────────── ERC-7201 Storage ─────────── */
    /// @custom:storage-location erc7201:poa.executor.storage
    struct Layout {
        address allowedCaller; // sole authorised governor
        IHats hats; // authority address in the original slot; IHats type preserves storage layout
        mapping(address => bool) authorizedHatMinters; // contracts authorized to request hat minting
        address pendingCaller;
        uint256 callerChangeTimestamp;
        // Reserved original Hats pointer from migration; never restored or written.
        address legacyHats;
        uint64 resumeAt;
        uint256 rotationNonce;
    }

    bytes32 private constant _STORAGE_SLOT = keccak256("poa.executor.storage");

    function _layout() private pure returns (Layout storage s) {
        bytes32 slot = _STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /* ─────────── Events ─────────── */
    event CallerSet(address indexed caller);
    event CallerChangeProposed(address indexed newCaller, uint256 effectiveAt);
    event CallerChangeCancelled();
    event BatchExecuted(uint256 indexed proposalId, uint256 calls);
    event CallExecuted(uint256 indexed proposalId, uint256 indexed index, address target, uint256 value);
    event Swept(address indexed to, uint256 amount);
    event HatsSet(address indexed hats);
    /// @notice Emitted when {setMembershipAuthority} repoints (or restores) the `hats` slot (§4.7).
    event HatsRepointed(address indexed hats);
    event HatMinterAuthorized(address indexed minter, bool authorized);
    event HatsMinted(address indexed user, uint256[] hatIds);
    event ModuleConfigured(address indexed target, bytes4 indexed selector);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /* ─────────── Initialiser ─────────── */
    function initialize(address owner_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        __Ownable_init(owner_);
        __Pausable_init();
        __ReentrancyGuard_init();
    }

    /* ─────────── Governor management ─────────── */

    /// @notice Instant set only allowed for first-time setup (allowedCaller == address(0)), restricted to owner
    function setCaller(address newCaller) external {
        if (newCaller == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        if (l.allowedCaller != address(0)) revert UnauthorizedCaller();
        if (msg.sender != owner()) revert UnauthorizedCaller();
        l.allowedCaller = newCaller;
        emit CallerSet(newCaller);
    }

    /// @notice Propose a new caller (subject to CALLER_CHANGE_DELAY)
    function proposeCaller(address newCaller) external {
        if (msg.sender == address(this) && newCaller.code.length == 0) revert ContractRequired();
        if (newCaller == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        if (msg.sender != l.allowedCaller && msg.sender != owner() && msg.sender != address(this)) {
            revert UnauthorizedCaller();
        }
        ++l.rotationNonce;
        l.pendingCaller = newCaller;
        l.callerChangeTimestamp = block.timestamp;
        emit CallerChangeProposed(newCaller, block.timestamp + CALLER_CHANGE_DELAY);
    }

    /// @notice Accept the pending caller after the timelock delay
    function pendingCallerChange() external view returns (address pending, uint256 readyAt, uint256 nonce) {
        Layout storage l = _layout();
        return (
            l.pendingCaller,
            l.pendingCaller == address(0) ? 0 : l.callerChangeTimestamp + CALLER_CHANGE_DELAY,
            l.rotationNonce
        );
    }

    /// @notice Governance commits to one nomination; replacing it invalidates outstanding accept ballots.
    function acceptProposedCaller(address expected, uint256 nonce) external {
        Layout storage l = _layout();
        if (l.pendingCaller != expected || l.rotationNonce != nonce) revert UnexpectedPendingCaller();
        if (expected.code.length == 0) revert ContractRequired();
        _acceptCaller();
    }

    function acceptCaller() external {
        _acceptCaller();
    }

    function _acceptCaller() private {
        Layout storage l = _layout();
        if (l.pendingCaller == address(0)) revert ZeroAddress();
        if (block.timestamp < l.callerChangeTimestamp + CALLER_CHANGE_DELAY) revert TimelockNotExpired();
        if (msg.sender != l.allowedCaller && msg.sender != owner() && msg.sender != address(this)) {
            revert UnauthorizedCaller();
        }
        l.allowedCaller = l.pendingCaller;
        l.pendingCaller = address(0);
        l.callerChangeTimestamp = 0;
        emit CallerSet(l.allowedCaller);
    }

    /// @notice Cancel a pending caller change
    function cancelCallerChange() external {
        Layout storage l = _layout();
        if (msg.sender != l.allowedCaller && msg.sender != owner() && msg.sender != address(this)) {
            revert UnauthorizedCaller();
        }
        l.pendingCaller = address(0);
        l.callerChangeTimestamp = 0;
        emit CallerChangeCancelled();
    }

    /* ─────────── Hat minting management ─────────── */
    function setHatMinterAuthorization(address minter, bool authorized) external {
        if (minter == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        // Authorized callers: the owner, the allowed caller (governance), or the Executor itself.
        // The self-call path lets a governance batch authorize a hat minter on an org whose owner
        // is already renounced. Only explicitly listed selectors can self-target.
        if (msg.sender != owner() && msg.sender != l.allowedCaller && msg.sender != address(this)) {
            revert UnauthorizedCaller();
        }
        l.authorizedHatMinters[minter] = authorized;
        emit HatMinterAuthorized(minter, authorized);
    }

    /// @notice Set the org's nonzero MembershipAuthority. Governance-only; no legacy rollback.
    function setMembershipAuthority(address authority) external {
        Layout storage l = _layout();
        if (msg.sender != owner() && msg.sender != l.allowedCaller && msg.sender != address(this)) {
            revert UnauthorizedCaller();
        }
        if (authority == address(0)) revert ZeroAddress();
        if (IMembershipAuthority(authority).executor() != address(this)) revert UnauthorizedCaller();
        l.hats = IHats(authority);
        emit HatsRepointed(address(l.hats));
    }

    function mintHatsForUser(address user, uint256[] calldata hatIds) external {
        Layout storage l = _layout();
        if (!l.authorizedHatMinters[msg.sender]) revert UnauthorizedCaller();
        if (user == address(0)) revert ZeroAddress();
        // L-60 fix: cap the caller-supplied array to bound gas / prevent grief.
        if (hatIds.length > MAX_HATS_PER_MINT) revert TooManyHats();

        address authority = membershipAuthority();
        if (authority == address(0)) revert ZeroAddress();

        // Mint each authority subject to the user
        for (uint256 i = 0; i < hatIds.length; i++) {
            if (!l.hats.mintHat(hatIds[i], user)) revert UnexpectedReturn(i);
        }

        emit HatsMinted(user, hatIds);
    }

    /* ─────────── Batch execution ─────────── */
    function execute(uint256 proposalId, Call[] calldata batch) external override whenNotPaused nonReentrant {
        if (msg.sender != _layout().allowedCaller) revert UnauthorizedCaller();
        uint256 len = batch.length;
        if (len == 0) revert EmptyBatch();
        if (len > MAX_CALLS_PER_BATCH) revert TooManyCalls();

        for (uint256 i; i < len;) {
            Call calldata action = batch[i];
            if (action.target == address(this)) {
                bytes4 sel = bytes4(action.data);
                if (
                    sel != this.setHatMinterAuthorization.selector && sel != this.setMembershipAuthority.selector
                        && sel != this.proposeCaller.selector && sel != this.acceptProposedCaller.selector
                        && sel != this.cancelCallerChange.selector && sel != this.pause.selector
                        && sel != this.checkedCall.selector && sel != this.callWithPostcondition.selector
                        && sel != this.assertState.selector
                ) revert TargetSelf();
            }
            bytes memory ret = _invoke(i, action.target, action.value, action.data, CallMode.Write);
            // Ordinary calls support void methods and canonical boolean success. Methods returning
            // other values use checkedCall with a proposal-committed expected response.
            if (ret.length != 0 && (ret.length != 32 || abi.decode(ret, (uint256)) != 1)) revert UnexpectedReturn(i);

            emit CallExecuted(proposalId, i, batch[i].target, batch[i].value);
            unchecked {
                ++i;
            }
        }
        emit BatchExecuted(proposalId, len);
    }

    /// @notice Typed batch action. Preserves this proxy as target caller and checks the complete ABI response.
    function checkedCall(address target, bytes calldata data, bytes32 expectedReturnHash) external payable {
        if (msg.sender != address(this)) revert UnauthorizedCaller();
        if (target == address(this)) revert TargetSelf();
        bytes memory result = _invoke(0, target, msg.value, data, CallMode.Write);
        if (keccak256(result) != expectedReturnHash) revert UnexpectedReturn(0);
    }

    /// @notice For a method with a dynamic result, verify the resulting target state in this same call.
    enum WriteResult {
        ExactHash,
        Dynamic
    }

    function callWithPostcondition(
        address target,
        bytes calldata data,
        WriteResult policy,
        bytes32 expectedWriteHash,
        bytes calldata query,
        bytes32 expectedStateHash
    ) external payable {
        if (msg.sender != address(this)) revert UnauthorizedCaller();
        if (target == address(this)) revert TargetSelf();
        if (policy == WriteResult.ExactHash) {
            bytes memory response = _invoke(0, target, msg.value, data, CallMode.Write);
            if (keccak256(response) != expectedWriteHash) revert UnexpectedReturn(0);
        } else {
            if (expectedWriteHash != bytes32(0)) revert UnexpectedReturn(0);
            _invoke(0, target, msg.value, data, CallMode.DynamicWrite);
        }
        bytes memory state = _invoke(0, target, 0, query, CallMode.Read);
        if (keccak256(state) != expectedStateHash) revert UnexpectedReturn(0);
    }

    /// @notice Place after an action in the same batch to assert observable state before committing.
    function assertState(address target, bytes calldata query, bytes32 expectedReturnHash) external {
        if (msg.sender != address(this)) revert UnauthorizedCaller();
        bytes memory result = _invoke(0, target, 0, query, CallMode.Read);
        if (keccak256(result) != expectedReturnHash) revert UnexpectedReturn(0);
    }

    function _invoke(uint256 index, address target, uint256 value, bytes calldata data, CallMode mode)
        private
        returns (bytes memory result)
    {
        if (target == address(0)) revert ZeroAddress();
        bool readOnly = mode == CallMode.Read;
        // Only an explicit value transfer with empty calldata may target an address without code.
        if (target.code.length == 0 && (readOnly || data.length != 0 || value == 0)) revert ContractRequired();
        bool ok;
        uint256 size;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, data.offset, data.length)
            switch readOnly
            case 1 { ok := staticcall(gas(), target, ptr, data.length, 0, 0) }
            default { ok := call(gas(), target, value, ptr, data.length, 0, 0) }
            size := returndatasize()
        }
        if (ok && mode == CallMode.DynamicWrite) {
            // Accept a single ABI bytes/string or array of 32-byte words. Check the head only,
            // including the exact payload extent, so returning more data cannot force a large copy.
            if (size < 64 || size % 32 != 0) revert UnexpectedReturn(index);
            uint256 offset;
            uint256 length;
            assembly ("memory-safe") {
                returndatacopy(0, 0, 64)
                offset := mload(0)
                length := mload(32)
            }
            uint256 payload = size - 64;
            bool bytesShape = length <= payload && payload - length < 32;
            if (offset != 32 || (!bytesShape && length != payload / 32)) revert UnexpectedReturn(index);
            return new bytes(0);
        }
        if (ok && size > MAX_RETURN_BYTES) revert ReturnDataTooLarge(index);
        result = new bytes(size > MAX_RETURN_BYTES ? MAX_RETURN_BYTES : size);
        assembly ("memory-safe") { returndatacopy(add(result, 32), 0, mload(result)) }
        if (!ok) revert CallFailed(index, result);
    }

    /* ─────────── Beacon ownership ─────────── */
    function acceptBeaconOwnership(address beacon) external onlyOwner {
        SwitchableBeacon(beacon).acceptOwnership();
    }

    /* ─────────── Guardian helpers ─────────── */
    function pause() external {
        if (msg.sender != address(this) && msg.sender != owner()) revert UnauthorizedCaller();
        _layout().resumeAt = uint64(block.timestamp + MAX_PAUSE);
        _pause();
    }

    function recoverExpiredPause() external {
        if (!paused()) return;
        Layout storage l = _layout();
        if (l.resumeAt == 0) {
            // Legacy paused proxy: start a bounded recovery clock once.
            l.resumeAt = uint64(block.timestamp + MAX_PAUSE);
            return;
        }
        if (block.timestamp < l.resumeAt) revert RecoveryTooEarly();
        _unpause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /* ─────────── ETH recovery ─────────── */
    function sweep(address payable to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = address(this).balance;
        // L-11 fix: use call instead of transfer so contract recipients (multisigs,
        // smart wallets) with >2300-gas receive/fallback hooks don't break sweeps.
        (bool ok,) = to.call{value: bal}("");
        if (!ok) revert SweepFailed();
        emit Swept(to, bal);
    }

    /* ─────────── Module Configuration ─────────── */
    /**
     * @notice Generic owner-gated bootstrap relay: perform an arbitrary call THROUGH the Executor.
     * @dev Bootstrap-only lifecycle (precedent: {configureParticipationToken}/{configureVouching},
     *      the C-01 pattern). During org deployment the owner is the OrgDeployer, so this lets the
     *      deployer invoke executor-gated setters on freshly deployed modules — e.g.
     *      authority governance configuration and the sibling
     *      modules' `setConfigAdmin` (executor-gated) — with `msg.sender == executor`, exactly as a
     *      governance batch would. It is DEAD on live orgs: immediately after deployment OrgDeployer
     *      calls `renounceOwnership()`, so `owner() == address(0)` and this reverts for everyone.
     *      Live-org adoption instead drives these same setters through governance batches
     *      ({execute}). Bubbles the callee's revert data on failure via {CallFailed}.
     * @param target Module to call (non-zero).
     * @param data ABI-encoded call (selector + args).
     * @return The raw return data of the call.
     */
    function configureModule(address target, bytes calldata data) external onlyOwner returns (bytes memory) {
        if (target == address(0)) revert ZeroAddress();
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) revert CallFailed(0, ret);
        emit ModuleConfigured(target, bytes4(data));
        return ret;
    }

    /**
     * @notice One-shot wiring of the org's ParticipationToken during initial setup.
     * @dev C-01 fix: the token's `setTaskManager` / `setEducationHub` are now
     *      executor-only. Since this Executor IS the token's `executor`, routing
     *      the initial wiring through here (owner-gated) lets OrgDeployer configure
     *      the token before renouncing ownership without reopening the setters to
     *      arbitrary callers. Only callable by owner (the OrgDeployer) before the
     *      post-deploy `renounceOwnership`.
     * @param token The ParticipationToken proxy
     * @param taskManager The TaskManager authorized to mint (required, non-zero)
     * @param educationHub The EducationHub authorized to mint (address(0) = skip)
     */
    function configureParticipationToken(address token, address taskManager, address educationHub) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        IParticipationTokenConfig(token).setTaskManager(taskManager);
        if (educationHub != address(0)) {
            IParticipationTokenConfig(token).setEducationHub(educationHub);
        }
    }

    /// @notice Set the founder's issuance policy before the executor renounces bootstrap ownership.
    function configureInitialRewardLimits(
        address token,
        address educationHub,
        uint256 epochCap,
        uint256 awardCap,
        uint128 educationCap
    ) external onlyOwner {
        IParticipationTokenConfig(token).setIssuanceLimits(epochCap, awardCap);
        if (educationCap != 0) {
            if (educationHub == address(0) || educationCap > awardCap) revert InvalidRewardPolicy();
            IEducationRewardPolicy(educationHub).setCreatorRewardCap(educationCap);
        }
    }

    /* ─────────── View Helpers ─────────── */
    function allowedCaller() external view returns (address) {
        return _layout().allowedCaller;
    }

    /// @notice Historical address getter; migrated orgs return their authority here.
    /// @dev    Exposed so authorized hat-minter modules (e.g. ZkEmailInvites) can reach the same Hats
    ///         reference the Executor mints through — without carrying a duplicate, migration-sensitive
    ///         Hats field in their own ERC-7201 storage. Pure getter: safe to add via impl upgrade.
    function hats() external view returns (IHats) {
        return _layout().hats;
    }

    /// @notice Whether `minter` is authorized to request hat minting via {mintHatsForUser}.
    function isAuthorizedHatMinter(address minter) external view returns (bool) {
        return _layout().authorizedHatMinters[minter];
    }

    /// @notice The org's authority, or zero for an inactive, unmigrated module.
    function membershipAuthority() public view returns (address) {
        address authority = address(_layout().hats);
        if (authority == address(0)) return address(0);
        try IMembershipAuthority(authority).executor() returns (address executor_) {
            return executor_ == address(this) ? authority : address(0);
        } catch {
            return address(0);
        }
    }

    /* accept ETH for payable calls within a batch */
    receive() external payable {}
}
