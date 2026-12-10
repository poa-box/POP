// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

/*──────────────────── OpenZeppelin Upgradeables ────────────────────*/
import {Initializable} from "@openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";

/*──────────────────── Interfaces ────────────────────────────────────*/
import {IAccount} from "./interfaces/IAccount.sol";
import {IPasskeyAccount} from "./interfaces/IPasskeyAccount.sol";
import {PackedUserOperation} from "./interfaces/PackedUserOperation.sol";

/// @notice Interface for reading factory config
interface IPasskeyAccountFactoryConfig {
    struct GlobalConfig {
        address poaGuardian;
        uint48 recoveryDelay;
        uint8 maxCredentialsPerAccount;
        bool paused;
    }

    function getGlobalConfig() external view returns (GlobalConfig memory);
}

interface IPasskeyRecoveryManager {
    function walletRecoveryEpoch(address beacon) external view returns (bytes32 format, uint256 epoch);
}

/*──────────────────── Libraries ────────────────────────────────────*/
import {WebAuthnLib} from "./libs/WebAuthnLib.sol";
import {P256Verifier} from "./libs/P256Verifier.sol";

/**
 * @title PasskeyAccount
 * @author POA Team
 * @notice ERC-4337 smart contract wallet with WebAuthn/Passkey authentication
 * @dev Features:
 *      - Multi-passkey support (up to maxCredentials per org)
 *      - M-of-N threshold multi-guardian recovery with time delay (H-04). Recovery is DISABLED by
 *        default (no guardians, threshold 0) until the owner configures a guardian set. A single
 *        guardian can never stage a recovery; `recoveryThreshold` distinct guardians must approve.
 *      - Per-org credential tracking to prevent account selling
 *      - EIP-7951 native P256 signature verification
 *
 *      Architecture:
 *      - Uses ERC-7201 namespaced storage for upgrade safety
 *      - Deployed via BeaconProxy for upgradeability
 *      - Integrates with ERC-4337 EntryPoint v0.7
 */
contract PasskeyAccount is Initializable, IAccount, IPasskeyAccount {
    /*──────────────────────────── Constants ────────────────────────────*/

    /// @notice ERC-4337 EntryPoint v0.7 address (same on all chains)
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;

    /// @notice Signature validation failed return value
    uint256 internal constant SIG_VALIDATION_FAILED = 1;

    /// @notice Maximum number of credentials per account (global limit)
    uint8 internal constant MAX_CREDENTIALS = 10;

    /// @notice Minimum recovery delay (1 day)
    uint48 internal constant MIN_RECOVERY_DELAY = 1 days;

    /// @notice Module identifier
    bytes4 public constant MODULE_ID = bytes4(keccak256("PasskeyAccount"));

    uint48 public constant MAX_RECOVERY_DELAY = 365 days;
    bytes32 private constant _CREDENTIAL_PROOF_TYPEHASH = keccak256(
        "PasskeyCredentialProof(uint256 chainId,address account,bytes32 credentialId,bytes32 publicKeyX,bytes32 publicKeyY,uint256 generation)"
    );
    bytes32 private constant _RECOVERY_EPOCH_FORMAT = keccak256("poa.recovery.epoch.v1");
    bytes32 private constant _BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address private immutable _recoveryImplementation = address(this);

    error RecoveryDelayTooLong();

    /*──────────────────────── ERC-7201 Storage ──────────────────────────*/

    /// @custom:storage-location erc7201:poa.passkeyaccount.storage
    /// @dev APPEND-ONLY. New H-04 (M-of-N recovery) fields are appended at the END of the struct.
    ///      Existing deployed accounts read those appended slots as zero: guardians == [] and
    ///      recoveryThreshold == 0, which by design means recovery is DISABLED until the owner
    ///      configures a guardian set. The legacy single `guardian` field is now INERT (it grants
    ///      no recovery power); it is retained only to preserve the storage layout.
    struct Layout {
        // Factory that created this account
        address factory;
        // Passkey credentials
        mapping(bytes32 => PasskeyCredential) credentials;
        bytes32[] credentialIds;
        // Legacy guardian and recovery fields. Only recoveryDelay and recoveryRequests remain in use.
        address guardian;
        uint48 recoveryDelay;
        mapping(bytes32 => RecoveryRequest) recoveryRequests;
        bytes32[] pendingRecoveryIds;
        // ── H-04: M-of-N multi-guardian recovery (APPENDED — reads as empty on legacy accounts) ──
        address[] guardians;
        mapping(address => bool) isGuardianMap;
        uint256 recoveryThreshold;
        // Per-proposal guardian approval accounting.
        // proposalId = keccak256(credentialId, pubKeyX, pubKeyY)
        mapping(bytes32 => uint256) recoveryApprovals;
        mapping(bytes32 => mapping(address => bool)) recoveryApprovedBy;
        // A6: legacy approval keys and pending requests are outside every live policy version.
        uint256 recoveryPolicyChanges;
        mapping(bytes32 => uint256) recoveryRequestVersions;
        mapping(uint256 => bytes32[]) pendingRecoveriesByVersion;
        mapping(bytes32 => uint256) pendingRecoveryIndexes;
        mapping(bytes32 => uint256) recoveryApprovalRounds;
        mapping(bytes32 => bool) credentialProven;
        uint256 announcedRecoveryVersion;
        mapping(bytes32 => uint256) credentialGeneration;
    }

    bytes32 private constant _STORAGE_SLOT = keccak256("poa.passkeyaccount.storage");

    function _layout() private pure returns (Layout storage s) {
        bytes32 slot = _STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /*──────────────────────────── Modifiers ────────────────────────────*/

    /// @notice Restrict to EntryPoint only
    modifier onlyEntryPoint() {
        if (msg.sender != ENTRY_POINT) revert OnlyEntryPoint();
        _;
    }

    /// @notice Restrict to self-calls (via EntryPoint execution)
    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    /// @notice Restrict to a registered M-of-N recovery guardian
    modifier onlyGuardian() {
        if (!_layout().isGuardianMap[msg.sender]) revert NotAGuardian();
        _;
    }

    /// @notice Restrict to a registered recovery guardian or the account itself
    modifier onlyGuardianOrSelf() {
        Layout storage l = _layout();
        if (!l.isGuardianMap[msg.sender] && msg.sender != address(this)) {
            revert OnlyGuardianOrSelf();
        }
        _;
    }

    /*──────────────────────────── Constructor ──────────────────────────*/

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /*──────────────────────────── Initializer ──────────────────────────*/

    /**
     * @notice Initialize the passkey account
     * @param factory_ The factory that created this account
     * @param credentialId Initial credential ID
     * @param pubKeyX Initial credential public key X
     * @param pubKeyY Initial credential public key Y
     * @dev M-06: no guardian/recovery-delay config is baked in here, so the counterfactual
     *      account address is a pure function of (factory, credentialId, pubKeyX, pubKeyY, salt)
     *      and never depends on mutable factory config. The account starts with NO guardians and
     *      threshold 0 (recovery DISABLED). The owner configures the M-of-N guardian set lazily
     *      via addGuardian / setRecoveryThreshold (owner self-calls through the EntryPoint).
     *      The recovery delay defaults to MIN_RECOVERY_DELAY and can be raised via setRecoveryDelay.
     */
    function initialize(address factory_, bytes32 credentialId, bytes32 pubKeyX, bytes32 pubKeyY) external initializer {
        if (factory_ == address(0)) revert ZeroAddress();
        if (pubKeyX == bytes32(0) || pubKeyY == bytes32(0)) revert InvalidSignature();
        if (!P256Verifier.isValidPublicKey(pubKeyX, pubKeyY)) revert InvalidPublicKey();

        Layout storage l = _layout();

        l.factory = factory_;
        // Recovery starts DISABLED: no guardians, threshold 0. Delay defaults to the minimum.
        l.recoveryDelay = MIN_RECOVERY_DELAY;

        // Register initial credential
        l.credentials[credentialId] = PasskeyCredential({
            publicKeyX: pubKeyX, publicKeyY: pubKeyY, createdAt: uint64(block.timestamp), signCount: 0, active: true
        });
        l.credentialIds.push(credentialId);

        emit CredentialAdded(credentialId, uint64(block.timestamp));
    }

    /*──────────────────────────── ERC-4337 IAccount ────────────────────*/

    /**
     * @notice Validate a UserOperation signature
     * @param userOp The UserOperation to validate
     * @param userOpHash Hash of the UserOperation
     * @param missingAccountFunds Amount to pay to EntryPoint
     * @return validationData 0 for success, 1 for failure
     */
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash, uint256 missingAccountFunds)
        external
        override
        onlyEntryPoint
        returns (uint256 validationData)
    {
        // Verify the WebAuthn signature
        validationData = _validateSignature(userOp.signature, userOpHash);

        // Pay prefund to EntryPoint
        if (missingAccountFunds > 0) {
            // solhint-disable-next-line no-unused-vars
            (bool success,) = payable(msg.sender).call{value: missingAccountFunds}("");
            // Return value intentionally ignored - EntryPoint validates the deposit
        }
    }

    /**
     * @notice Validate the WebAuthn signature
     * @param signature Encoded WebAuthn signature
     * @param userOpHash The challenge (userOpHash)
     * @return validationData 0 for success, 1 for failure
     */
    function _validateSignature(bytes calldata signature, bytes32 userOpHash)
        internal
        returns (uint256 validationData)
    {
        // Decode the signature
        // Format: credentialId(32) || WebAuthnAuth
        if (signature.length < 32) {
            return SIG_VALIDATION_FAILED;
        }

        bytes32 credentialId = bytes32(signature[0:32]);
        Layout storage l = _layout();

        // Get the credential
        PasskeyCredential storage cred = l.credentials[credentialId];
        if (!cred.active) {
            return SIG_VALIDATION_FAILED;
        }

        // Decode WebAuthn auth data
        WebAuthnLib.WebAuthnAuth memory auth = abi.decode(signature[32:], (WebAuthnLib.WebAuthnAuth));

        // Verify with signCount check
        (bool valid, uint32 newSignCount) = WebAuthnLib.verifyWithSignCount(
            auth,
            userOpHash,
            cred.publicKeyX,
            cred.publicKeyY,
            false, // Don't require user verification (UP is enough)
            cred.signCount
        );

        if (!valid) {
            return SIG_VALIDATION_FAILED;
        }

        // Update signCount
        cred.signCount = newSignCount;
        l.credentialProven[credentialId] = true;

        return 0;
    }

    /*──────────────────────────── Credential Management ───────────────*/

    /// @inheritdoc IPasskeyAccount
    function addCredential(bytes32 credentialId, bytes32 pubKeyX, bytes32 pubKeyY) external override onlySelf {
        if (pubKeyX == bytes32(0) || pubKeyY == bytes32(0)) revert InvalidSignature();
        if (!P256Verifier.isValidPublicKey(pubKeyX, pubKeyY)) revert InvalidPublicKey();
        Layout storage l = _layout();

        // Check if credential already exists
        if (l.credentials[credentialId].createdAt != 0) {
            revert CredentialExists();
        }

        // Check global limit from factory config
        uint8 maxCreds = _getMaxCredentials();
        if (l.credentialIds.length >= maxCreds) {
            revert MaxCredentialsReached();
        }

        // Add credential
        l.credentials[credentialId] = PasskeyCredential({
            publicKeyX: pubKeyX, publicKeyY: pubKeyY, createdAt: uint64(block.timestamp), signCount: 0, active: true
        });
        l.credentialIds.push(credentialId);
        ++l.credentialGeneration[credentialId];

        emit CredentialAdded(credentialId, uint64(block.timestamp));
    }

    /// @notice Record proof that the active credential can sign for this account before rotating keys.
    function proveCredential(bytes32 credentialId, WebAuthnLib.WebAuthnAuth calldata auth) external onlySelf {
        Layout storage l = _layout();
        PasskeyCredential storage cred = l.credentials[credentialId];
        if (!cred.active) revert InvalidSignature();
        if (!P256Verifier.isValidPublicKey(cred.publicKeyX, cred.publicKeyY)) revert InvalidPublicKey();
        (bool valid, uint32 newSignCount) = WebAuthnLib.verifyWithSignCount(
            auth, credentialProofChallenge(credentialId), cred.publicKeyX, cred.publicKeyY, false, cred.signCount
        );
        if (!valid) revert InvalidSignature();
        cred.signCount = newSignCount;
        l.credentialProven[credentialId] = true;
    }

    function credentialProofChallenge(bytes32 credentialId) public view returns (bytes32) {
        Layout storage l = _layout();
        PasskeyCredential storage cred = l.credentials[credentialId];
        return keccak256(
            abi.encode(
                _CREDENTIAL_PROOF_TYPEHASH,
                block.chainid,
                address(this),
                credentialId,
                cred.publicKeyX,
                cred.publicKeyY,
                l.credentialGeneration[credentialId]
            )
        );
    }

    /// @inheritdoc IPasskeyAccount
    function removeCredential(bytes32 credentialId) external override onlySelf {
        Layout storage l = _layout();

        // Cannot remove last credential
        if (l.credentialIds.length <= 1) {
            revert CannotRemoveLastCredential();
        }

        PasskeyCredential storage cred = l.credentials[credentialId];
        if (cred.createdAt == 0) {
            revert CredentialNotFound();
        }

        if (cred.active) _requireOtherActiveCredential(l, credentialId);

        // Remove from array
        _removeCredentialFromArray(credentialId);

        // Delete credential
        delete l.credentials[credentialId];
        delete l.credentialProven[credentialId];

        emit CredentialRemoved(credentialId);
    }

    /// @inheritdoc IPasskeyAccount
    function setCredentialActive(bytes32 credentialId, bool active) external override onlySelf {
        Layout storage l = _layout();
        PasskeyCredential storage cred = l.credentials[credentialId];

        if (cred.createdAt == 0) {
            revert CredentialNotFound();
        }

        if (!active && cred.active) _requireOtherActiveCredential(l, credentialId);
        cred.active = active;
        emit CredentialStatusChanged(credentialId, active);
    }

    /*──────────────────────────── Guardian Management (M-of-N) ────────*/

    /// @inheritdoc IPasskeyAccount
    function addGuardian(address newGuardian) external override onlySelf {
        if (newGuardian == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        if (l.isGuardianMap[newGuardian]) revert GuardianAlreadyExists();

        l.isGuardianMap[newGuardian] = true;
        l.guardians.push(newGuardian);
        _advanceRecoveryPolicy(l);

        emit GuardianAdded(newGuardian);
    }

    /// @inheritdoc IPasskeyAccount
    function removeGuardian(address oldGuardian) external override onlySelf {
        Layout storage l = _layout();
        if (!l.isGuardianMap[oldGuardian]) revert GuardianDoesNotExist();

        l.isGuardianMap[oldGuardian] = false;
        _removeGuardianFromArray(oldGuardian);
        _advanceRecoveryPolicy(l);

        emit GuardianRemoved(oldGuardian);

        // Keep the invariant threshold <= guardian count: if removing a guardian drops the
        // count below the current threshold, lower the threshold to the new count (which may
        // be 0, disabling recovery). This prevents an unreachable-quorum lockout state.
        uint256 count = l.guardians.length;
        if (l.recoveryThreshold > count) {
            uint256 oldThreshold = l.recoveryThreshold;
            l.recoveryThreshold = count;
            emit RecoveryThresholdUpdated(oldThreshold, count);
        }
    }

    /// @inheritdoc IPasskeyAccount
    function setRecoveryThreshold(uint256 newThreshold) external override onlySelf {
        Layout storage l = _layout();
        if (newThreshold > l.guardians.length) revert ThresholdExceedsGuardianCount();

        uint256 oldThreshold = l.recoveryThreshold;
        l.recoveryThreshold = newThreshold;
        if (oldThreshold != newThreshold) _advanceRecoveryPolicy(l);

        emit RecoveryThresholdUpdated(oldThreshold, newThreshold);
    }

    /// @inheritdoc IPasskeyAccount
    function setRecoveryDelay(uint48 newDelay) external override onlySelf {
        Layout storage l = _layout();
        uint48 oldDelay = l.recoveryDelay;

        if (newDelay > MAX_RECOVERY_DELAY) revert RecoveryDelayTooLong();

        // Enforce minimum delay
        l.recoveryDelay = newDelay < MIN_RECOVERY_DELAY ? MIN_RECOVERY_DELAY : newDelay;

        if (oldDelay != l.recoveryDelay) _advanceRecoveryPolicy(l);
        emit RecoveryDelayUpdated(oldDelay, l.recoveryDelay);
    }

    /*──────────────────────────── Recovery Functions ──────────────────*/

    /// @inheritdoc IPasskeyAccount
    function computeRecoveryProposalId(bytes32 credentialId, bytes32 pubKeyX, bytes32 pubKeyY)
        public
        pure
        override
        returns (bytes32 proposalId)
    {
        return keccak256(abi.encodePacked(credentialId, pubKeyX, pubKeyY));
    }

    /// @inheritdoc IPasskeyAccount
    /// @dev H-04: a single guardian can no longer stage a recovery. Each distinct guardian records
    ///      one approval against the (credentialId, pubKeyX, pubKeyY) proposal; only once
    ///      `recoveryThreshold` distinct guardians have approved is the recovery staged (delay timer
    ///      started). With no guardians / threshold 0, recovery is DISABLED and this reverts.
    function approveRecovery(bytes32 credentialId, bytes32 pubKeyX, bytes32 pubKeyY) external override onlyGuardian {
        if (pubKeyX == bytes32(0) || pubKeyY == bytes32(0)) revert InvalidSignature();
        Layout storage l = _layout();

        // Recovery must be enabled: a non-zero threshold and at least that many guardians.
        uint256 version = syncRecoveryPolicy();
        uint256 threshold = l.recoveryThreshold;
        if (version == 0 || threshold == 0) revert RecoveryDisabled();

        // H-04 hardening: staged recovery key must be a valid on-curve P-256 point.
        if (!P256Verifier.isValidPublicKey(pubKeyX, pubKeyY)) revert InvalidPublicKey();

        // New credential must not already exist.
        if (l.credentials[credentialId].createdAt != 0) revert CredentialExists();

        bytes32 proposalId = computeRecoveryProposalId(credentialId, pubKeyX, pubKeyY);

        (bytes32 roundBase, bytes32 approvalKey) = _recoveryApprovalKey(l, proposalId, version);
        if (l.recoveryApprovedBy[approvalKey][msg.sender]) revert AlreadyApproved();
        l.recoveryApprovedBy[approvalKey][msg.sender] = true;

        uint256 approvals = ++l.recoveryApprovals[approvalKey];
        emit RecoveryApproved(proposalId, msg.sender, approvals);
        if (approvals < threshold) return;

        bytes32 recoveryId = keccak256(abi.encode(approvalKey));
        uint256 scheduled = block.timestamp + _effectiveRecoveryDelay(l.recoveryDelay);
        if (scheduled > type(uint48).max) revert RecoveryDelayTooLong();
        uint48 executeAfter = uint48(scheduled);
        l.recoveryRequests[recoveryId] = RecoveryRequest({
            credentialId: credentialId, pubKeyX: pubKeyX, pubKeyY: pubKeyY, executeAfter: executeAfter, cancelled: false
        });
        l.recoveryRequestVersions[recoveryId] = version;
        bytes32[] storage pending = l.pendingRecoveriesByVersion[version];
        l.pendingRecoveryIndexes[recoveryId] = pending.length;
        pending.push(recoveryId);
        ++l.recoveryApprovalRounds[roundBase];

        emit RecoveryInitiated(recoveryId, credentialId, msg.sender, executeAfter);
    }

    /// @inheritdoc IPasskeyAccount
    function completeRecovery(bytes32 recoveryId) external override {
        Layout storage l = _layout();
        RecoveryRequest storage request = l.recoveryRequests[recoveryId];

        if (!_isPendingRecovery(l, recoveryId, request)) revert RecoveryNotPending();

        if (block.timestamp < request.executeAfter) {
            revert RecoveryDelayNotPassed();
        }

        // Delete all existing credentials from mapping and clear the array.
        // This prevents unbounded array growth from repeated recoveries.
        uint256 credCount = l.credentialIds.length;
        for (uint256 i = 0; i < credCount; i++) {
            bytes32 existingCredId = l.credentialIds[i];
            if (l.credentials[existingCredId].active) {
                emit CredentialStatusChanged(existingCredId, false);
            }
            delete l.credentials[existingCredId];
            delete l.credentialProven[existingCredId];
        }
        // Clear the credentialIds array
        while (l.credentialIds.length > 0) {
            l.credentialIds.pop();
        }

        // Add only the new recovery credential
        bytes32 credentialId = request.credentialId;

        l.credentials[credentialId] = PasskeyCredential({
            publicKeyX: request.pubKeyX,
            publicKeyY: request.pubKeyY,
            createdAt: uint64(block.timestamp),
            signCount: 0,
            active: true
        });
        l.credentialIds.push(credentialId);
        ++l.credentialGeneration[credentialId];

        // Mark recovery as completed by setting executeAfter to 0
        request.executeAfter = 0;

        _advanceRecoveryPolicy(l);

        emit RecoveryCompleted(recoveryId, credentialId);
        emit CredentialAdded(credentialId, uint64(block.timestamp));
    }

    /// @inheritdoc IPasskeyAccount
    function cancelRecovery(bytes32 recoveryId) external override onlyGuardianOrSelf {
        Layout storage l = _layout();
        RecoveryRequest storage request = l.recoveryRequests[recoveryId];

        if (!_isPendingRecovery(l, recoveryId, request)) revert RecoveryNotPending();

        request.cancelled = true;
        bytes32[] storage pending = l.pendingRecoveriesByVersion[recoveryPolicyVersion()];
        uint256 index = l.pendingRecoveryIndexes[recoveryId];
        bytes32 lastId = pending[pending.length - 1];
        pending[index] = lastId;
        l.pendingRecoveryIndexes[lastId] = index;
        pending.pop();
        delete l.pendingRecoveryIndexes[recoveryId];

        emit RecoveryCancelled(recoveryId);
    }

    /*──────────────────────────── Execution Functions ─────────────────*/

    /// @inheritdoc IPasskeyAccount
    function execute(address target, uint256 value, bytes calldata data)
        external
        override
        returns (bytes memory result)
    {
        // Can be called by EntryPoint or self
        if (msg.sender != ENTRY_POINT && msg.sender != address(this)) {
            revert OnlySelf();
        }

        bool success;
        (success, result) = target.call{value: value}(data);

        if (!success) {
            // Bubble up revert reason
            assembly {
                revert(add(result, 32), mload(result))
            }
        }

        emit Executed(target, value, data, result);
    }

    /// @inheritdoc IPasskeyAccount
    function executeBatch(address[] calldata targets, uint256[] calldata values, bytes[] calldata datas)
        external
        override
    {
        // Can be called by EntryPoint or self
        if (msg.sender != ENTRY_POINT && msg.sender != address(this)) {
            revert OnlySelf();
        }

        if (targets.length != values.length || targets.length != datas.length) {
            revert ArrayLengthMismatch();
        }

        for (uint256 i = 0; i < targets.length; i++) {
            (bool success, bytes memory result) = targets[i].call{value: values[i]}(datas[i]);

            if (!success) {
                assembly {
                    revert(add(result, 32), mload(result))
                }
            }
        }

        emit BatchExecuted(targets.length);
    }

    /*──────────────────────────── View Functions ──────────────────────*/

    /// @inheritdoc IPasskeyAccount
    function getCredential(bytes32 credentialId) external view override returns (PasskeyCredential memory credential) {
        return _layout().credentials[credentialId];
    }

    /// @inheritdoc IPasskeyAccount
    function getCredentialIds() external view override returns (bytes32[] memory) {
        return _layout().credentialIds;
    }

    /// @inheritdoc IPasskeyAccount
    function guardian() external view override returns (address) {
        return _layout().guardian;
    }

    /// @inheritdoc IPasskeyAccount
    function getGuardians() external view override returns (address[] memory) {
        return _layout().guardians;
    }

    /// @inheritdoc IPasskeyAccount
    function isGuardian(address account) external view override returns (bool) {
        return _layout().isGuardianMap[account];
    }

    /// @inheritdoc IPasskeyAccount
    function recoveryThreshold() external view override returns (uint256) {
        return _layout().recoveryThreshold;
    }

    /// @inheritdoc IPasskeyAccount
    function recoveryApprovalCount(bytes32 proposalId) external view override returns (uint256) {
        Layout storage l = _layout();
        (, bytes32 approvalKey) = _recoveryApprovalKey(l, proposalId, recoveryPolicyVersion());
        return l.recoveryApprovals[approvalKey];
    }

    /// @inheritdoc IPasskeyAccount
    function hasApprovedRecovery(bytes32 proposalId, address guardianAddr) external view override returns (bool) {
        Layout storage l = _layout();
        (, bytes32 approvalKey) = _recoveryApprovalKey(l, proposalId, recoveryPolicyVersion());
        return l.recoveryApprovedBy[approvalKey][guardianAddr];
    }

    /// @inheritdoc IPasskeyAccount
    function recoveryDelay() external view override returns (uint48) {
        return _effectiveRecoveryDelay(_layout().recoveryDelay);
    }

    function _effectiveRecoveryDelay(uint48 delay) private pure returns (uint48) {
        if (delay > MAX_RECOVERY_DELAY) return MAX_RECOVERY_DELAY;
        return delay < MIN_RECOVERY_DELAY ? MIN_RECOVERY_DELAY : delay;
    }

    /// @inheritdoc IPasskeyAccount
    function getRecoveryRequest(bytes32 recoveryId) external view override returns (RecoveryRequest memory) {
        Layout storage l = _layout();
        RecoveryRequest memory request = l.recoveryRequests[recoveryId];
        if (request.executeAfter != 0) {
            uint256 version = recoveryPolicyVersion();
            if (version == 0 || l.recoveryRequestVersions[recoveryId] != version) request.cancelled = true;
        }
        return request;
    }

    /// @notice Identifies implementations that enforce the manager-backed recovery epoch.
    function recoveryEpochFormat() external view returns (bytes32) {
        return address(this) == _recoveryImplementation ? _RECOVERY_EPOCH_FORMAT : bytes32(0);
    }

    /// @inheritdoc IPasskeyAccount
    /// @dev Zero disables recovery for deployments without an epoch-aware canonical beacon manager.
    function recoveryPolicyVersion() public view override returns (uint256) {
        address beacon;
        bytes32 slot = _BEACON_SLOT;
        assembly {
            beacon := sload(slot)
        }
        (bool ok, bytes memory result) = beacon.staticcall(abi.encodeWithSignature("owner()"));
        if (!ok || result.length != 32) return 0;
        address manager = address(uint160(uint256(abi.decode(result, (bytes32)))));
        (ok, result) = manager.staticcall(abi.encodeCall(IPasskeyRecoveryManager.walletRecoveryEpoch, (beacon)));
        if (!ok || result.length != 64) return 0;
        (bytes32 format, uint256 epoch) = abi.decode(result, (bytes32, uint256));
        if (format != _RECOVERY_EPOCH_FORMAT || epoch == 0 || epoch > type(uint120).max) return 0;

        // Reserve a distinct namespace from the predecessor and the earlier hashed domain.
        uint256 policy = _layout().recoveryPolicyChanges + 1;
        return (1 << 254) | (epoch << 128) | policy;
    }

    /// @notice Announce the current policy after a beacon upgrade for wallets and indexers.
    function syncRecoveryPolicy() public returns (uint256 version) {
        Layout storage l = _layout();
        version = recoveryPolicyVersion();
        if (l.announcedRecoveryVersion != version) {
            l.announcedRecoveryVersion = version;
            emit RecoveryPolicyVersionChanged(version);
        }
    }

    /// @inheritdoc IPasskeyAccount
    function getPendingRecoveryIds() external view override returns (bytes32[] memory) {
        return _layout().pendingRecoveriesByVersion[recoveryPolicyVersion()];
    }

    /// @inheritdoc IPasskeyAccount
    function factory() external view override returns (address) {
        return _layout().factory;
    }

    /*──────────────────────────── Internal Helpers ────────────────────*/

    /**
     * @notice Remove a credential ID from the array
     * @param credentialId The credential ID to remove
     */
    function _removeCredentialFromArray(bytes32 credentialId) internal {
        Layout storage l = _layout();
        uint256 length = l.credentialIds.length;

        for (uint256 i = 0; i < length; i++) {
            if (l.credentialIds[i] == credentialId) {
                // Swap with last element and pop
                l.credentialIds[i] = l.credentialIds[length - 1];
                l.credentialIds.pop();
                break;
            }
        }
    }

    /**
     * @notice Remove a guardian from the guardian array (swap-and-pop)
     * @param guardianAddr The guardian address to remove
     */
    function _removeGuardianFromArray(address guardianAddr) private {
        Layout storage l = _layout();
        uint256 len = l.guardians.length;
        for (uint256 i = 0; i < len; i++) {
            if (l.guardians[i] == guardianAddr) {
                l.guardians[i] = l.guardians[len - 1];
                l.guardians.pop();
                break;
            }
        }
    }

    function _requireOtherActiveCredential(Layout storage l, bytes32 excludedId) private view {
        uint256 length = l.credentialIds.length;
        for (uint256 i = 0; i < length; ++i) {
            bytes32 id = l.credentialIds[i];
            PasskeyCredential storage cred = l.credentials[id];
            if (
                id != excludedId && cred.active && l.credentialProven[id]
                    && P256Verifier.isValidPublicKey(cred.publicKeyX, cred.publicKeyY)
            ) return;
        }
        revert CannotRemoveLastCredential();
    }

    function _advanceRecoveryPolicy(Layout storage l) private {
        if (++l.recoveryPolicyChanges >= type(uint128).max) revert RecoveryDisabled();
        syncRecoveryPolicy();
    }

    function _recoveryApprovalKey(Layout storage l, bytes32 proposalId, uint256 version)
        private
        view
        returns (bytes32 roundBase, bytes32 approvalKey)
    {
        roundBase = keccak256(abi.encode(version, proposalId));
        approvalKey = keccak256(abi.encode(roundBase, l.recoveryApprovalRounds[roundBase]));
    }

    function _isPendingRecovery(Layout storage l, bytes32 recoveryId, RecoveryRequest storage request)
        private
        view
        returns (bool)
    {
        if (request.executeAfter == 0 || request.cancelled) return false;
        uint256 version = recoveryPolicyVersion();
        return version != 0 && l.recoveryRequestVersions[recoveryId] == version;
    }

    /// @notice Get max credentials from factory's global config
    /// @dev Falls back to hardcoded MAX_CREDENTIALS if factory call fails
    function _getMaxCredentials() internal view returns (uint8) {
        Layout storage l = _layout();
        if (l.factory == address(0)) {
            return MAX_CREDENTIALS;
        }

        try IPasskeyAccountFactoryConfig(l.factory).getGlobalConfig() returns (
            IPasskeyAccountFactoryConfig.GlobalConfig memory config
        ) {
            return config.maxCredentialsPerAccount > 0 ? config.maxCredentialsPerAccount : MAX_CREDENTIALS;
        } catch {
            return MAX_CREDENTIALS;
        }
    }

    /*──────────────────────────── Receive ETH ─────────────────────────*/

    receive() external payable {}
}
