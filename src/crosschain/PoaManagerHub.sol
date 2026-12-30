// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IMailbox} from "./interfaces/IHyperlane.sol";
import {RemoteCommand} from "./RemoteCommand.sol";
import {PoaManager} from "../PoaManager.sol";

/// @title PoaManagerHub
/// @notice Home-chain wrapper around PoaManager that propagates beacon upgrades
///         to satellite chains via Hyperlane.
/// @dev    Deploy on the home chain, then transfer PoaManager ownership to this contract.
///         All admin calls (addContractType, upgradeBeacon) go through the Hub.
contract PoaManagerHub is Ownable2Step {
    /*──────────── Types ───────────*/
    struct SatelliteConfig {
        uint32 domain; // Hyperlane domain ID
        bytes32 satellite; // Satellite contract address as bytes32
        bool active;
    }

    /*──────────── Constants ───────────*/
    /// @dev Message type tags for the satellite to distinguish upgrade vs addType
    uint8 internal constant MSG_UPGRADE_BEACON = 0x01;
    uint8 internal constant MSG_ADD_CONTRACT_TYPE = 0x02;
    uint8 internal constant MSG_ADMIN_CALL = 0x03;

    /*──────────── Immutables ──────────*/
    PoaManager public immutable poaManager;
    IMailbox public immutable mailbox;

    /*──────────── Storage ─────────────*/
    SatelliteConfig[] public satellites;
    uint256 public activeSatelliteCount;
    bool public paused;
    error ReviewedReleaseRequired();
    mapping(bytes32 => uint64) public dispatchedSequence;
    mapping(bytes32 => mapping(uint64 => bytes32)) public dispatchedDigest;
    event ExpiredSkipDispatched(uint32 indexed domain, bytes32 indexed stream, uint64 sequence, bytes32 oldDigest);
    event CommandDispatched(uint32 indexed destination, bytes32 indexed messageId, bytes32 indexed digest);
    error InvalidCommand();

    /*──────────── Errors ──────────────*/
    error IsPaused();
    error ZeroAddress();
    error NoActiveSatellites();
    error CannotRenounce();
    error TransferFailed();
    error DuplicateDomain(uint32 domain);
    error SatelliteNotActive();

    /*──────────── Events ──────────────*/
    event CrossChainUpgradeDispatched(bytes32 indexed typeId, address newImpl, string version);
    event CrossChainAddTypeDispatched(bytes32 indexed typeId, string typeName, address impl);
    event CrossChainAdminCallDispatched(address indexed target, bytes data);
    event SatelliteRegistered(uint32 indexed domain, address satellite);
    event SatelliteRemoved(uint32 indexed domain);
    event PauseSet(bool paused);

    /*──────────── Constructor ─────────*/
    constructor(address _poaManager, address _mailbox) Ownable(msg.sender) {
        if (_poaManager == address(0) || _mailbox == address(0)) revert ZeroAddress();
        poaManager = PoaManager(_poaManager);
        mailbox = IMailbox(_mailbox);
    }

    /*══════════════════ Upgrade Functions ══════════════════*/

    /// @notice Legacy ABI, retired. Use executeReviewed with per-domain commitments.
    function upgradeBeaconCrossChain(string calldata typeName, address newImpl, string calldata version)
        external
        payable
        onlyOwner
    {
        revert ReviewedReleaseRequired();
    }

    /// @notice Upgrade a beacon on the home chain only (no cross-chain propagation).
    function upgradeBeaconLocal(string calldata typeName, address newImpl, string calldata version) external onlyOwner {
        poaManager.upgradeBeacon(typeName, newImpl, version);
    }

    /*══════════════════ Contract Type Functions ══════════════════*/

    /// @notice Register a new contract type on the home chain only.
    function addContractType(string calldata typeName, address impl) external onlyOwner {
        poaManager.addContractType(typeName, impl);
    }

    /// @notice Legacy ABI, retired. Use executeReviewed with per-domain commitments.
    function addContractTypeCrossChain(string calldata typeName, address impl) external payable onlyOwner {
        revert ReviewedReleaseRequired();
    }

    /*══════════════════ Admin Call Passthrough ══════════════════*/

    /// @notice Execute an arbitrary call through the local PoaManager.
    /// @dev Governance (Executor → Hub → PM) can use this to call admin functions
    ///      on sub-contracts that gate on `msg.sender == poaManager`.
    function adminCall(address target, bytes calldata data) external onlyOwner returns (bytes memory) {
        return poaManager.adminCall(target, data);
    }

    /// @notice Legacy ABI, retired. Use executeReviewed with per-domain commitments.
    function adminCallCrossChain(address target, bytes calldata data) external payable onlyOwner {
        revert ReviewedReleaseRequired();
    }

    /*══════════════════ Registry Passthrough ══════════════════*/

    /// @notice Update the ImplementationRegistry on the local PoaManager.
    function updateImplRegistry(address registryAddr) external onlyOwner {
        poaManager.updateImplRegistry(registryAddr);
    }

    /*══════════════════ Satellite Management ══════════════════*/

    function registerSatellite(uint32 domain, address satellite) external onlyOwner {
        if (satellite == address(0)) revert ZeroAddress();

        // Reject duplicate active domains — prevents double-dispatch and fee burn
        uint256 len = satellites.length;
        for (uint256 i; i < len;) {
            if (satellites[i].domain == domain && satellites[i].active) {
                revert DuplicateDomain(domain);
            }
            unchecked {
                ++i;
            }
        }

        satellites.push(
            SatelliteConfig({domain: domain, satellite: bytes32(uint256(uint160(satellite))), active: true})
        );
        ++activeSatelliteCount;
        emit SatelliteRegistered(domain, satellite);
    }

    function removeSatellite(uint256 index) external onlyOwner {
        if (!satellites[index].active) revert SatelliteNotActive();
        uint32 domain = satellites[index].domain;
        satellites[index].active = false;
        --activeSatelliteCount;
        emit SatelliteRemoved(domain);
    }

    function satelliteCount() external view returns (uint256) {
        return satellites.length;
    }

    /*══════════════════ Ownership Safety ══════════════════*/

    /// @dev Ownership cannot be renounced — losing it bricks the Hub permanently.
    function renounceOwnership() public pure override {
        revert CannotRenounce();
    }

    /// @notice Transfer PoaManager ownership (e.g. to a replacement Hub).
    function transferPoaManagerOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        poaManager.transferOwnership(newOwner);
    }

    /*══════════════════ Emergency ══════════════════*/

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit PauseSet(_paused);
    }

    /// @notice Rescue ETH stuck in this contract (e.g. excess fees from dispatch calls).
    function withdrawETH(address payable to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = address(this).balance;
        (bool ok,) = to.call{value: balance}("");
        if (!ok) revert TransferFailed();
    }

    /*══════════════════ Internal ══════════════════*/

    /// @notice Apply exactly the reviewed local command and dispatch the approved payload and fee
    /// to every active destination. All local effects and dispatches revert together on failure.
    function executeReviewed(RemoteCommand.Release calldata release) external payable onlyOwner {
        _executeReviewed(release);
    }

    function _executeReviewed(RemoteCommand.Release memory release) internal {
        if (paused) revert IsPaused();
        if (activeSatelliteCount == 0) revert NoActiveSatellites();
        if (
            release.hub != address(this) || release.chainId != block.chainid
                || release.validUntil < block.timestamp + RemoteCommand.DELIVERY_MARGIN
                || release.destinations.length != activeSatelliteCount
        ) revert InvalidCommand();

        RemoteCommand.Action memory action = release.home;
        _checkAction(action);
        bytes32 typeId = keccak256(bytes(action.typeName));
        if (action.kind == MSG_UPGRADE_BEACON) {
            if (poaManager.getCurrentImplementationById(typeId) != action.previousImplementation) {
                revert InvalidCommand();
            }
            poaManager.upgradeBeacon(action.typeName, action.target, action.version);
            emit CrossChainUpgradeDispatched(typeId, action.target, action.version);
        } else if (action.kind == MSG_ADD_CONTRACT_TYPE) {
            poaManager.addContractType(action.typeName, action.target);
            emit CrossChainAddTypeDispatched(typeId, action.typeName, action.target);
        } else {
            bytes memory result = poaManager.adminCall(action.target, action.data);
            RemoteCommand.checkReturn(result, action.returnHash);
            emit CrossChainAdminCallDispatched(action.target, action.data);
        }
        RemoteCommand.checkState(action.afterChecks);
        uint256 remainingFee = msg.value;
        for (uint256 i; i < release.destinations.length; ++i) {
            RemoteCommand.Destination memory dest = release.destinations[i];
            if (i > 0 && dest.index <= release.destinations[i - 1].index) revert InvalidCommand();
            if (
                dest.action.kind != action.kind || keccak256(bytes(dest.action.typeName)) != typeId
                    || keccak256(bytes(dest.action.version)) != keccak256(bytes(action.version))
            ) revert InvalidCommand();
            if (dest.fee > remainingFee) revert InvalidCommand();
            remainingFee -= dest.fee;
            _dispatchReviewed(dest, release.validUntil);
        }
        if (remainingFee != 0) {
            (bool ok,) = msg.sender.call{value: remainingFee}("");
            if (!ok) revert TransferFailed();
        }
    }

    function _checkAction(RemoteCommand.Action memory action) private view {
        if (action.kind < 1 || action.kind > 3) revert InvalidCommand();
        RemoteCommand.checkCode(action.target, action.runtimeHash);
        for (uint256 i; i < action.dependencies.length; ++i) {
            RemoteCommand.checkCode(action.dependencies[i].target, action.dependencies[i].runtimeHash);
        }
        if (action.kind == MSG_ADMIN_CALL && (action.beforeChecks.length == 0 || action.afterChecks.length == 0)) {
            revert InvalidCommand();
        }
        RemoteCommand.checkState(action.beforeChecks);
    }

    /// @notice Dispatch a destination-specific repair or retry without changing home state.
    function dispatchReviewed(RemoteCommand.Destination calldata destination, uint64 validUntil)
        external
        payable
        onlyOwner
    {
        if (paused) revert IsPaused();
        if (destination.fee != msg.value) revert InvalidCommand();
        _dispatchReviewed(destination, validUntil);
    }

    function _dispatchReviewed(RemoteCommand.Destination memory dest, uint64 validUntil) private {
        SatelliteConfig storage sat = satellites[dest.index];
        if (!sat.active) revert SatelliteNotActive();
        if (
            validUntil < block.timestamp + RemoteCommand.DELIVERY_MARGIN || dest.domain != sat.domain
                || bytes32(uint256(uint160(dest.recipient))) != sat.satellite || dest.action.runtimeHash == bytes32(0)
                || dest.action.target == address(0) || dest.action.kind < 1 || dest.action.kind > 3
        ) {
            revert InvalidCommand();
        }
        if (
            dest.action.kind == MSG_ADMIN_CALL
                && (dest.action.beforeChecks.length == 0 || dest.action.afterChecks.length == 0)
        ) revert InvalidCommand();
        _dispatch(sat, dest.action, validUntil, dest.fee);
    }

    function _dispatch(SatelliteConfig storage sat, RemoteCommand.Action memory action, uint64 validUntil, uint256 fee)
        private
    {
        bytes32 key = keccak256(abi.encode(sat.domain, sat.satellite, RemoteCommand.stream(action)));
        RemoteCommand.Envelope memory env = RemoteCommand.Envelope({
            destination: sat.domain,
            recipient: address(uint160(uint256(sat.satellite))),
            sequence: ++dispatchedSequence[key],
            validUntil: validUntil,
            action: action
        });
        bytes memory payload = abi.encode(RemoteCommand.VERSION, env);
        dispatchedDigest[key][env.sequence] = keccak256(payload);
        bytes32 messageId = mailbox.dispatch{value: fee}(sat.domain, sat.satellite, payload);
        emit CommandDispatched(sat.domain, messageId, keccak256(payload));
    }

    /// @notice Explicitly close an expired sequence without applying its effects. Authenticated
    /// by the Hub owner, including the full original command, its deadline and its destination.
    function skipExpired(uint256 index, RemoteCommand.Envelope calldata original) external payable onlyOwner {
        if (paused) revert IsPaused();
        SatelliteConfig storage sat = satellites[index];
        bytes32 stream = RemoteCommand.stream(original.action);
        bytes32 key = keccak256(abi.encode(sat.domain, sat.satellite, stream));
        bytes32 digest = keccak256(abi.encode(RemoteCommand.VERSION, original));
        if (
            !sat.active || original.validUntil >= block.timestamp || original.destination != sat.domain
                || bytes32(uint256(uint160(original.recipient))) != sat.satellite
                || dispatchedDigest[key][original.sequence] != digest
        ) {
            revert InvalidCommand();
        }
        mailbox.dispatch{value: msg.value}(sat.domain, sat.satellite, abi.encode(RemoteCommand.SKIP_EXPIRED, original));
        emit ExpiredSkipDispatched(sat.domain, stream, original.sequence, digest);
    }

    /// @dev Accept ETH (e.g. Hyperlane fee refunds).
    receive() external payable {}
}
