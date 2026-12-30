// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RemoteCommand} from "./RemoteCommand.sol";
import {IMailbox, IMessageRecipient} from "./interfaces/IHyperlane.sol";
import {PoaManager} from "../PoaManager.sol";

/// @title PoaManagerSatellite
/// @notice Remote-chain receiver that applies beacon upgrades dispatched by the Hub.
/// @dev    Deploy on each satellite chain. Owns a local PoaManager instance.
///         Only accepts Hyperlane messages from the Hub on the home chain.
contract PoaManagerSatellite is Ownable2Step, IMessageRecipient {
    /*──────────── Constants ───────────*/
    uint8 internal constant MSG_UPGRADE_BEACON = 0x01;
    uint8 internal constant MSG_ADD_CONTRACT_TYPE = 0x02;
    uint8 internal constant MSG_ADMIN_CALL = 0x03;

    /*──────────── Immutables ──────────*/
    PoaManager public immutable poaManager;
    address public immutable mailbox;
    uint32 public immutable hubDomain;
    bytes32 public immutable hubAddress;

    /*──────────── Storage ─────────────*/
    bool public paused;
    mapping(bytes32 => uint64) public appliedSequence;
    error InvalidDestination();
    error ExpiredCommand();
    error StaleCommand();
    error RuntimeHashMismatch(address target);
    error UnexpectedPredecessor();
    error UnexpectedResult();
    event ExpiredCommandSkipped(bytes32 indexed digest, bytes32 indexed stream, uint64 sequence);
    event CommandApplied(bytes32 indexed digest, bytes32 indexed stream, uint64 sequence);

    /*──────────── Errors ──────────────*/
    error UnauthorizedMailbox();
    error UnauthorizedOrigin();
    error UnauthorizedSender();
    error UnknownMessageType();
    error ZeroAddress();
    error IsPaused();
    error CannotRenounce();

    /*──────────── Events ──────────────*/
    event UpgradeReceived(bytes32 indexed typeId, address newImpl, string version, uint32 origin);
    event ContractTypeReceived(bytes32 indexed typeId, string typeName, address impl, uint32 origin);
    event AdminCallReceived(address indexed target, bytes data, uint32 origin);
    event PauseSet(bool paused);

    /*──────────── Constructor ─────────*/
    constructor(address _poaManager, address _mailbox, uint32 _hubDomain, address _hubAddress) Ownable(msg.sender) {
        if (_poaManager == address(0) || _mailbox == address(0) || _hubAddress == address(0)) {
            revert ZeroAddress();
        }
        poaManager = PoaManager(_poaManager);
        mailbox = _mailbox;
        hubDomain = _hubDomain;
        hubAddress = bytes32(uint256(uint160(_hubAddress)));
    }

    /*══════════════════ Hyperlane Receiver ══════════════════*/

    /// @notice Called by the Hyperlane Mailbox when a message arrives from the Hub.
    /// @dev    Validates origin chain, sender address, and mailbox caller.
    function handle(uint32 _origin, bytes32 _sender, bytes calldata _body) external override {
        if (msg.sender != mailbox) revert UnauthorizedMailbox();
        if (_origin != hubDomain) revert UnauthorizedOrigin();
        if (_sender != hubAddress) revert UnauthorizedSender();
        if (paused) revert IsPaused();

        uint8 format = abi.decode(_body[:32], (uint8));
        if (format != RemoteCommand.VERSION && format != RemoteCommand.SKIP_EXPIRED) revert UnknownMessageType();
        (, RemoteCommand.Envelope memory env) = abi.decode(_body, (uint8, RemoteCommand.Envelope));
        if (env.recipient != address(this) || env.destination != IMailbox(mailbox).localDomain()) {
            revert InvalidDestination();
        }
        RemoteCommand.Action memory action = env.action;
        bytes32 key = RemoteCommand.stream(action);
        if (env.sequence != appliedSequence[key] + 1) revert StaleCommand();
        appliedSequence[key] = env.sequence;
        if (format == RemoteCommand.SKIP_EXPIRED) {
            if (block.timestamp <= env.validUntil) revert ExpiredCommand();
            emit ExpiredCommandSkipped(keccak256(abi.encode(RemoteCommand.VERSION, env)), key, env.sequence);
            return;
        }
        if (block.timestamp > env.validUntil) revert ExpiredCommand();
        RemoteCommand.checkCode(action.target, action.runtimeHash);
        for (uint256 i; i < action.dependencies.length; ++i) {
            RemoteCommand.checkCode(action.dependencies[i].target, action.dependencies[i].runtimeHash);
        }
        RemoteCommand.checkState(action.beforeChecks);
        bytes32 typeId = keccak256(bytes(action.typeName));
        if (action.kind == MSG_UPGRADE_BEACON) {
            if (poaManager.getCurrentImplementationById(typeId) != action.previousImplementation) {
                revert UnexpectedPredecessor();
            }
            poaManager.upgradeBeacon(action.typeName, action.target, action.version);
            emit UpgradeReceived(typeId, action.target, action.version, _origin);
        } else if (action.kind == MSG_ADD_CONTRACT_TYPE) {
            poaManager.addContractType(action.typeName, action.target);
            emit ContractTypeReceived(typeId, action.typeName, action.target, _origin);
        } else if (action.kind == MSG_ADMIN_CALL) {
            if (action.beforeChecks.length == 0 || action.afterChecks.length == 0) revert UnexpectedResult();
            bytes memory result = poaManager.adminCall(action.target, action.data);
            RemoteCommand.checkReturn(result, action.returnHash);
            emit AdminCallReceived(action.target, action.data, _origin);
        } else {
            revert UnknownMessageType();
        }
        RemoteCommand.checkState(action.afterChecks);
        emit CommandApplied(keccak256(_body), key, env.sequence);
    }

    /*══════════════════ Ownership Safety ══════════════════*/

    /// @dev Ownership cannot be renounced — losing it bricks the satellite permanently.
    function renounceOwnership() public pure override {
        revert CannotRenounce();
    }

    /*══════════════════ Pause ══════════════════*/

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit PauseSet(_paused);
    }

    /*══════════════════ Admin Call Passthrough ══════════════════*/

    /// @notice Execute an arbitrary call through the local PoaManager.
    /// @dev Owner can use this to call admin functions on sub-contracts
    ///      that gate on `msg.sender == poaManager`.
    function adminCall(address target, bytes calldata data) external onlyOwner returns (bytes memory) {
        return poaManager.adminCall(target, data);
    }

    /*══════════════════ Emergency / Direct Admin ══════════════════*/

    /// @notice Emergency local-only upgrade (bypasses cross-chain path).
    function upgradeBeaconDirect(string calldata typeName, address newImpl, string calldata version)
        external
        onlyOwner
    {
        poaManager.upgradeBeacon(typeName, newImpl, version);
    }

    /// @notice Register a new contract type locally.
    function addContractType(string calldata typeName, address impl) external onlyOwner {
        poaManager.addContractType(typeName, impl);
    }

    /// @notice Update the ImplementationRegistry on the local PoaManager.
    function updateImplRegistry(address registryAddr) external onlyOwner {
        poaManager.updateImplRegistry(registryAddr);
    }

    /// @notice Transfer PoaManager ownership (e.g. to a replacement satellite).
    function transferPoaManagerOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        poaManager.transferOwnership(newOwner);
    }
}
