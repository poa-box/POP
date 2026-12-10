// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {console2} from "forge-std/console2.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";
import {ModuleTypes} from "../../src/libs/ModuleTypes.sol";

interface IInstalledExecutorController {
    function owner() external view returns (address);
    function poaManager() external view returns (address);
    function upgradeBeaconDirect(string calldata kind, address candidate, string calldata version) external;
    function upgradeBeaconLocal(string calldata kind, address candidate, string calldata version) external;
}

/// @dev The installed Wave G Hub and Satellite have different local-only upgrade selectors.
abstract contract ProtocolExecutorRelease is Script {
    error WrongDeployment(address target);
    error UnexpectedVersion(string version);
    error UnexpectedState(address target);

    DeterministicDeployer internal constant DD = DeterministicDeployer(0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);
    address internal constant SIGNER = 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9;
    address internal constant V6 = 0xF731bC1019C7518077e490842b14400fA8Ff1791;
    bytes32 internal constant V6_HASH = 0x26c032ec40fade8efae386101ac5b0f5efa5da2c9ed9b2a51a86f91e7d5f9742;
    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

    struct Release {
        OrgRegistry orgs;
        ImplementationRegistry versions;
        IInstalledExecutorController controller;
        UpgradeableBeacon root;
        string version;
        bytes32 salt;
        address candidate;
    }

    struct OrgState {
        bytes32 org;
        address proxy;
        address physicalBeacon;
        address implementation;
        bool follows;
        bytes32 stateDigest;
    }

    function _release() internal view returns (Release memory r) {
        address manager;
        if (block.chainid == 100) {
            manager = 0x794fD39e75140ee1545B1B022E5486B7c863789b;
            r.controller = IInstalledExecutorController(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
            r.orgs = OrgRegistry(0x3744b372abc41589226313F2bB1dB3aCAa22A854);
            r.versions = ImplementationRegistry(0x72c16812aE2a6819F4d0D9E432A3818712fa5c63);
        } else if (block.chainid == 42161) {
            manager = 0xFF585Fae4A944cD173B19158C6FC5E08980b0815;
            r.controller = IInstalledExecutorController(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71);
            r.orgs = OrgRegistry(0x7B023B9566b96616D54935AE8De80579c93f62aC);
            r.versions = ImplementationRegistry(0x5e5F4269ef727FFDE6A62509C27A7C6c0D39dBB9);
        } else {
            revert WrongDeployment(address(0));
        }
        bytes32 controllerRuntime = block.chainid == 100
            ? bytes32(0xa462c5db7acab7582c495d67a7cfaabd43ba6a1de541a28aa24d82012e788756)
            : bytes32(0xea5c17ca5577e21f103b76d92752c5980768c4cec96b658757cb564e22e16319);
        if (
            address(r.controller).codehash != controllerRuntime
                || manager.codehash != 0xcb0db1370cd6336585c28579963d44e29fc698cff4a82728b4adb638441e0883
                || address(DD).codehash != keccak256(type(DeterministicDeployer).runtimeCode)
        ) revert WrongDeployment(manager);
        PoaManager pm = PoaManager(manager);
        r.root = UpgradeableBeacon(pm.getBeaconById(ModuleTypes.EXECUTOR_ID));
        if (
            r.controller.poaManager() != manager || pm.owner() != address(r.controller)
                || r.controller.owner() != SIGNER || DD.owner() != SIGNER || r.root.owner() != manager
                || address(pm.registry()) != address(r.versions) || r.versions.owner() != manager
                || r.versions.getImplementation("Executor", "v6") != V6 || V6.codehash != V6_HASH
        ) revert WrongDeployment(manager);
        r.version = vm.envOr("EXECUTOR_VERSION", string("v7"));
        if (bytes(r.version).length == 0) revert UnexpectedVersion(r.version);
        r.salt = DD.computeSalt("Executor", r.version);
        r.candidate = DD.computeAddress(r.salt);
    }

    function _preflight(Release memory r) internal view {
        if (r.root.implementation() != V6 || r.versions.getLatestImplementation("Executor") != V6) {
            revert WrongDeployment(address(r.root));
        }
        (bool found, bytes memory reason) =
            address(r.versions).staticcall(abi.encodeCall(r.versions.getImplementation, ("Executor", r.version)));
        if (found || reason.length != 4 || bytes4(reason) != ImplementationRegistry.VersionUnknown.selector) {
            revert UnexpectedVersion(r.version);
        }
        if (r.candidate.code.length != 0) _checkCandidate(r);
    }

    function _checkCandidate(Release memory r) internal view {
        if (r.candidate.codehash != keccak256(type(Executor).runtimeCode)) revert WrongDeployment(r.candidate);
    }

    function _stage(Release memory r) internal {
        if (r.candidate.code.length == 0) {
            if (DD.deploy(r.salt, type(Executor).creationCode) != r.candidate) revert WrongDeployment(r.candidate);
        }
        _checkCandidate(r);
    }

    function _call(Release memory r) internal view returns (bytes memory) {
        if (block.chainid == 100) {
            return abi.encodeCall(r.controller.upgradeBeaconDirect, ("Executor", r.candidate, r.version));
        }
        return abi.encodeCall(r.controller.upgradeBeaconLocal, ("Executor", r.candidate, r.version));
    }

    function _verified(Release memory r) internal view {
        _checkCandidate(r);
        if (
            r.root.implementation() != r.candidate || r.versions.getImplementation("Executor", r.version) != r.candidate
                || r.versions.getLatestImplementation("Executor") != r.candidate
        ) revert WrongDeployment(address(r.root));
    }

    function _org(Release memory r, bytes32 org) internal returns (OrgState memory s) {
        s.org = org;
        s.proxy = r.orgs.proxyOf(org, ModuleTypes.EXECUTOR_ID);
        (address orgExecutor,,, bool exists) = r.orgs.orgOf(org);
        if (!exists || orgExecutor != s.proxy) revert UnexpectedState(s.proxy);
        if (s.proxy == address(0)) return s;
        s.physicalBeacon = address(uint160(uint256(vm.load(s.proxy, BEACON_SLOT))));
        if (s.physicalBeacon != r.orgs.getContractBeacon(keccak256(abi.encodePacked(org, ModuleTypes.EXECUTOR_ID)))) {
            revert WrongDeployment(s.proxy);
        }
        // OZ v5 dispatches via an immutable. The reference proxy is created only in the script's
        // local EVM, outside any broadcast; its runtime commits to the expected physical beacon.
        if (s.proxy.codehash != address(new BeaconProxy(s.physicalBeacon, "")).codehash) {
            revert WrongDeployment(s.proxy);
        }
        s.implementation = UpgradeableBeacon(s.physicalBeacon).implementation();
        s.follows = s.physicalBeacon == address(r.root)
            || (SwitchableBeacon(s.physicalBeacon).mode() == SwitchableBeacon.Mode.Mirror
                && SwitchableBeacon(s.physicalBeacon).mirrorBeacon() == address(r.root));
        if (s.follows) {
            Executor e = Executor(payable(s.proxy));
            // v6 exposed no read method for an outstanding caller change.
            uint256 base = uint256(keccak256("poa.executor.storage"));
            s.stateDigest = keccak256(
                abi.encode(
                    vm.load(s.proxy, bytes32(base + 3)),
                    vm.load(s.proxy, bytes32(base + 4)),
                    e.owner(),
                    e.allowedCaller(),
                    e.hats(),
                    e.paused(),
                    s.proxy.balance,
                    e.isAuthorizedHatMinter(r.orgs.proxyOf(org, ModuleTypes.QUICK_JOIN_ID)),
                    e.isAuthorizedHatMinter(r.orgs.proxyOf(org, ModuleTypes.ZKEMAIL_INVITES_ID))
                )
            );
        }
    }

    function _checkFollowers(Release memory r, address expected, bool verifyV7) internal {
        uint256 following;
        uint256 n = r.orgs.orgCount();
        for (uint256 i; i < n; ++i) {
            OrgState memory s = _org(r, r.orgs.orgIds(i));
            if (!s.follows) continue;
            if (s.implementation != expected || (verifyV7 && Executor(payable(s.proxy)).MAX_RETURN_BYTES() != 1024)) {
                revert UnexpectedState(s.proxy);
            }
            ++following;
        }
        if (following == 0) revert UnexpectedState(address(r.root));
    }
}

/// @notice Rehearse both historical staging and the installed controller's own call on a local fork.
contract SimExecutorUpgrade is ProtocolExecutorRelease {
    function run() public virtual returns (address candidate, uint256 following) {
        vm.activeFork();
        Release memory r = _release();
        _preflight(r);
        OrgState[] memory before_ = new OrgState[](r.orgs.orgCount());
        for (uint256 i; i < before_.length; ++i) {
            before_[i] = _org(r, r.orgs.orgIds(i));
        }
        vm.startPrank(SIGNER);
        _stage(r);
        (bool ok, bytes memory reason) = address(r.controller).call(_call(r));
        if (!ok) {
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
        vm.stopPrank();
        _verified(r);
        for (uint256 i; i < before_.length; ++i) {
            OrgState memory prior = before_[i];
            OrgState memory after_ = _org(r, prior.org);
            if (
                after_.proxy != prior.proxy || after_.physicalBeacon != prior.physicalBeacon
                    || after_.follows != prior.follows || after_.stateDigest != prior.stateDigest
                    || after_.implementation != (prior.follows ? r.candidate : prior.implementation)
            ) {
                revert UnexpectedState(prior.proxy);
            }
            if (after_.follows) {
                ++following;
                Executor e = Executor(payable(after_.proxy));
                if (e.MAX_RETURN_BYTES() != 1024) revert UnexpectedState(after_.proxy);
                // Exercise the new checked execution path with a read-only assertion. Real governance must approve real writes.
                address governor = e.allowedCaller();
                if (!e.paused() && governor != address(0)) {
                    IExecutor.Call[] memory batch = new IExecutor.Call[](1);
                    batch[0] = IExecutor.Call(
                        address(e),
                        0,
                        abi.encodeCall(
                            e.assertState,
                            (address(e), abi.encodeCall(e.allowedCaller, ()), keccak256(abi.encode(governor)))
                        )
                    );
                    vm.prank(governor);
                    e.execute(0, batch);
                }
            }
        }
        if (following == 0) revert UnexpectedState(address(r.root));
        console2.log("Registered organizations inspected", before_.length);
        console2.log("Executor proxies following upgraded root", following);
        return (r.candidate, following);
    }
}

/// @notice Stages only the implementation. Sign with the historical CREATE3 owner.
contract StageExecutorUpgrade is ProtocolExecutorRelease {
    function run() external returns (address) {
        Release memory r = _release();
        _preflight(r);
        ReleaseSigner.startBroadcast(vm, SIGNER);
        _stage(r);
        vm.stopBroadcast();
        return r.candidate;
    }
}

/// @notice Returns exact calldata to the installed local controller; submit separately through its owner.
contract PrepareExecutorUpgrade is ProtocolExecutorRelease {
    function run() external returns (address sender, address target, bytes memory data) {
        Release memory r = _release();
        _preflight(r);
        _checkCandidate(r);
        _checkFollowers(r, V6, false);
        return (SIGNER, address(r.controller), _call(r));
    }
}

contract VerifyExecutorUpgrade is ProtocolExecutorRelease {
    function run() external returns (address candidate, address root) {
        Release memory r = _release();
        _verified(r);
        _checkFollowers(r, r.candidate, true);
        return (r.candidate, address(r.root));
    }
}
