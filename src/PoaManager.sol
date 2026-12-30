// SPDX‑License‑Identifier: MIT
pragma solidity ^0.8.17;

/*───────────────────────  PoaManager v1.0.1  ─────────────────────────*/
import {RemoteCommand} from "./crosschain/RemoteCommand.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "./ImplementationRegistry.sol";

contract PoaManager is Ownable(msg.sender) {
    /*──────────── Errors ───────────*/
    error TypeExists();
    error TypeUnknown();
    error ImplZero();
    error SameImplementation();
    error ManagedBeaconTarget();
    error UnapprovedRecoveryImplementation();

    bytes32 private constant _WALLET_TYPE = keccak256("PasskeyAccount");
    bytes32 private constant _REGISTRY_TYPE = keccak256("ImplementationRegistry");
    bytes32 private constant _RECOVERY_EPOCH_FORMAT = keccak256("poa.recovery.epoch.v1");

    /*──────────── Storage ──────────*/
    mapping(bytes32 => UpgradeableBeacon) public beacons; // typeId to beacon
    bytes32[] public typeIds;
    ImplementationRegistry public registry; // Remove immutable since we need to update it

    mapping(address => bool) private _managedBeacons;
    mapping(bytes32 => bool) public approvedRecoveryCodeHash;
    uint120 private _recoveryEpoch;

    /*──────────── Events ───────────*/
    event RecoveryImplementationApproved(bytes32 indexed codeHash);
    event BeaconCreated(bytes32 indexed typeId, string typeName, address beacon, address implementation);
    event BeaconUpgraded(bytes32 indexed typeId, address newImplementation, string version);
    event RegistryUpdated(address oldRegistry, address newRegistry);
    event InfrastructureDeployed(
        address orgDeployer,
        address orgRegistry,
        address implRegistry,
        address paymasterHub,
        address globalAccountRegistry,
        address passkeyAccountFactoryBeacon
    );

    constructor(address registryAddr) {
        // Allow a temporary zero address during initialization
        // This will be updated with updateImplRegistry
        registry = ImplementationRegistry(registryAddr);
    }

    /*──────────── Admin: update registry ───────────*/
    function updateImplRegistry(address registryAddr) external onlyOwner {
        if (registryAddr == address(0)) revert ImplZero();
        address oldRegistry = address(registry);
        registry = ImplementationRegistry(registryAddr);
        ++_recoveryEpoch;
        emit RegistryUpdated(oldRegistry, registryAddr);
    }

    /*──────────── Admin: register infrastructure ───────────*/
    function registerInfrastructure(
        address _orgDeployer,
        address _orgRegistry,
        address _implRegistry,
        address _paymasterHub,
        address _globalAccountRegistry,
        address _passkeyAccountFactoryBeacon
    ) external onlyOwner {
        emit InfrastructureDeployed(
            _orgDeployer,
            _orgRegistry,
            _implRegistry,
            _paymasterHub,
            _globalAccountRegistry,
            _passkeyAccountFactoryBeacon
        );
    }

    /*──────────── Internal utils ───────────*/
    function _id(string calldata s) internal pure returns (bytes32) {
        return keccak256(bytes(s));
    }

    /*──────────── Admin: add & bootstrap ───────────*/
    function addContractType(string calldata typeName, address impl) external onlyOwner {
        if (impl == address(0)) revert ImplZero();
        if (impl.code.length == 0) revert ImplZero();
        bytes32 tId = _id(typeName);
        if (address(beacons[tId]) != address(0)) revert TypeExists();

        UpgradeableBeacon beacon = new UpgradeableBeacon(impl, address(this));
        beacons[tId] = beacon;
        typeIds.push(tId);
        _managedBeacons[address(beacon)] = true;
        if (tId == _WALLET_TYPE) {
            _approveRecoveryImplementation(impl);
            ++_recoveryEpoch;
        }

        // Only try to register in the implementation registry if it exists
        // This allows us to register the ImplementationRegistry itself first
        if (address(registry) != address(0)) {
            registry.registerImplementation(typeName, "v1", impl, true);
        }

        emit BeaconCreated(tId, typeName, address(beacon), impl);
    }

    event WalletBeaconAdopted(address indexed beacon, address indexed implementation, uint256 epoch);
    error InvalidWalletBeacon();

    /// @notice Adopt the original beacon used by existing wallet proxies after its former owner
    /// installs the reviewed recovery-aware implementation and transfers this beacon to this manager.
    function adoptWalletBeacon(
        UpgradeableBeacon beacon,
        address implementation,
        bytes32 reviewedHash,
        string calldata version
    ) external {
        if (msg.sender != address(this)) _checkOwner();
        if (address(beacons[_WALLET_TYPE]) != address(0)) revert TypeExists();
        if (
            _managedBeacons[address(beacon)]
                || address(beacon).codehash != keccak256(type(UpgradeableBeacon).runtimeCode)
                || beacon.owner() != address(this) || beacon.implementation() != implementation
                || implementation.codehash != reviewedHash || address(registry).code.length == 0
        ) revert InvalidWalletBeacon();
        _approveRecoveryImplementation(implementation);
        beacons[_WALLET_TYPE] = beacon;
        typeIds.push(_WALLET_TYPE);
        _managedBeacons[address(beacon)] = true;
        ++_recoveryEpoch;
        registry.registerImplementation("PasskeyAccount", version, implementation, true);
        emit WalletBeaconAdopted(address(beacon), implementation, _recoveryEpoch);
    }

    /*──────────── Admin: upgrade ───────────*/
    function upgradeBeacon(string calldata typeName, address newImpl, string calldata version) external onlyOwner {
        if (newImpl == address(0)) revert ImplZero();
        if (newImpl.code.length == 0) revert ImplZero();
        bytes32 tId = _id(typeName);
        UpgradeableBeacon beacon = beacons[tId];
        if (address(beacon) == address(0)) revert TypeUnknown();
        if (beacon.implementation() == newImpl) revert SameImplementation();

        if (tId == _WALLET_TYPE && !approvedRecoveryCodeHash[newImpl.codehash]) {
            revert UnapprovedRecoveryImplementation();
        }
        if (tId == _WALLET_TYPE || tId == _REGISTRY_TYPE) ++_recoveryEpoch;

        // register & upgrade
        registry.registerImplementation(typeName, version, newImpl, true);
        beacon.upgradeTo(newImpl);

        emit BeaconUpgraded(tId, newImpl, version);
    }

    /*──────────── Admin: arbitrary call ───────────*/
    /// @notice Execute an arbitrary call from this contract.
    /// @dev Sub-contracts (OrgDeployer, PaymasterHub) gate admin functions behind
    ///      `msg.sender == address(this)`. This lets the owner invoke them.
    function adminCall(address target, bytes calldata data) external onlyOwner returns (bytes memory) {
        if (_managedBeacons[target]) revert ManagedBeaconTarget();
        if (target.code.length == 0) revert ImplZero();
        return RemoteCommand.callBounded(target, 0, data);
    }

    /// @notice Add reviewed recovery-compatible runtime code to the rollback portfolio.
    /// @dev Authorization is append-only. Installations still require a registered version.
    function approveRecoveryImplementation(address implementation) external {
        // The owner can route this through adminCall, including when the owner is the governance hub.
        if (msg.sender != address(this)) _checkOwner();
        _approveRecoveryImplementation(implementation);
    }

    function _approveRecoveryImplementation(address implementation) private {
        (bool ok, bytes memory result) = implementation.staticcall(abi.encodeWithSignature("recoveryEpochFormat()"));
        if (!ok || result.length != 32 || abi.decode(result, (bytes32)) != _RECOVERY_EPOCH_FORMAT) {
            revert UnapprovedRecoveryImplementation();
        }
        bytes32 codeHash = implementation.codehash;
        approvedRecoveryCodeHash[codeHash] = true;
        emit RecoveryImplementationApproved(codeHash);
    }

    /// @notice Returns a nonzero epoch only for the canonical wallet beacon in this portfolio.
    function walletRecoveryEpoch(address beacon) external view returns (bytes32 format, uint256 epoch) {
        format = _RECOVERY_EPOCH_FORMAT;
        if (beacon != address(0) && beacon == address(beacons[_WALLET_TYPE])) epoch = _recoveryEpoch;
    }

    /*──────────── Views ───────────*/
    function getBeaconById(bytes32 typeId) external view returns (address) {
        address b = address(beacons[typeId]);
        if (b == address(0)) revert TypeUnknown();
        return b;
    }

    function getCurrentImplementationById(bytes32 typeId) external view returns (address) {
        UpgradeableBeacon b = beacons[typeId];
        if (address(b) == address(0)) revert TypeUnknown();
        return b.implementation();
    }

    function contractTypeCount() external view returns (uint256) {
        return typeIds.length;
    }
}
