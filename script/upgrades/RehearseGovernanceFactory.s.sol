// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {console2} from "forge-std/console2.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {IWaveGAdmin} from "../accessv2/UpgradeWaveG.s.sol";
import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";

/// @notice Rehearse the installed owner -> local controller -> PoaManager -> OrgDeployer ceremony.
contract RehearseGovernanceFactory is SecurityCandidateStaging {
    bytes32 private constant TYPE_ID = keccak256("OrgDeployer");
    bytes32 private constant FACTORY_SLOT = keccak256("poa.orgdeployer.storage");
    bytes32 private constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    address internal constant PROXY = 0x1Ad59E785E3aec1c53069f78bEcC24EcFE6a5d1c;

    struct Route {
        OrgRegistry orgs;
        IWaveGAdmin controller;
        PoaManager manager;
        UpgradeableBeacon beacon;
        address predecessor;
        address oldFactory;
    }

    function run(string calldata file, bytes32 digest) public returns (address deployer, address governance) {
        vm.activeFork();
        Entry[] memory plan = _plan(file, digest);
        Entry[] memory pair = new Entry[](2);
        for (uint256 i; i < plan.length; ++i) {
            bytes32 name = keccak256(bytes(plan[i].name));
            if (name == TYPE_ID) {
                require(pair[0].predicted == address(0) && plan[i].isRegisteredType, "Duplicate or invalid deployer");
                pair[0] = plan[i];
            } else if (name == keccak256("GovernanceFactory")) {
                require(pair[1].predicted == address(0) && !plan[i].isRegisteredType, "Duplicate or invalid factory");
                pair[1] = plan[i];
            }
        }
        require(
            keccak256(bytes(pair[0].version)) == keccak256("v22")
                && keccak256(bytes(pair[1].version)) == keccak256("protocol-security-1"),
            "Missing reviewed deployer or factory"
        );
        Route memory r = _route();
        deployer = pair[0].predicted;
        governance = pair[1].predicted;
        bytes32 preserved = _stateDigest(r);
        vm.startPrank(SIGNER);
        _stage(pair);
        if (block.chainid == 100) r.controller.upgradeBeaconDirect("OrgDeployer", deployer, pair[0].version);
        else r.controller.upgradeBeaconLocal("OrgDeployer", deployer, pair[0].version);
        require(
            r.beacon.implementation() == deployer
                && r.manager.registry().getLatestImplementation("OrgDeployer") == deployer
                && r.manager.registry().getImplementation("OrgDeployer", pair[0].version) == deployer,
            "Deployer root upgrade failed"
        );
        (address installed,,) = OrgDeployer(PROXY).factories();
        require(installed == r.oldFactory && _stateDigest(r) == preserved, "Deployer upgrade changed existing state");
        vm.record();
        r.controller.adminCall(PROXY, abi.encodeCall(OrgDeployer.setGovernanceFactory, (governance)));
        vm.stopPrank();
        (, bytes32[] memory writes) = vm.accesses(PROXY);
        require(writes.length > 0, "Factory pointer was not written");
        for (uint256 i; i < writes.length; ++i) {
            require(writes[i] == FACTORY_SLOT, "Unexpected OrgDeployer storage write");
        }
        (installed,,) = OrgDeployer(PROXY).factories();
        require(
            installed == governance && governance.codehash == pair[1].runtimeHash
                && deployer.codehash == pair[0].runtimeHash
                && vm.load(PROXY, FACTORY_SLOT) == bytes32(uint256(uint160(governance)))
                && _stateDigest(r) == preserved,
            "Incorrect factory or existing state changed"
        );
        console2.log("OrgDeployer v22", deployer);
        console2.log("GovernanceFactory", governance);
        console2.log("Existing organizations", r.orgs.orgCount());
    }

    function _route() private returns (Route memory r) {
        if (block.chainid == 100) {
            r.orgs = OrgRegistry(0x3744b372abc41589226313F2bB1dB3aCAa22A854);
            r.controller = IWaveGAdmin(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
            r.manager = PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b);
        } else {
            r.orgs = OrgRegistry(0x7B023B9566b96616D54935AE8De80579c93f62aC);
            r.controller = IWaveGAdmin(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71);
            r.manager = PoaManager(0xFF585Fae4A944cD173B19158C6FC5E08980b0815);
        }
        r.beacon = UpgradeableBeacon(r.manager.getBeaconById(TYPE_ID));
        require(
            r.controller.owner() == SIGNER && r.controller.poaManager() == address(r.manager)
                && r.manager.owner() == address(r.controller) && r.beacon.owner() == address(r.manager)
                && r.orgs.owner() == PROXY
                && address(uint160(uint256(vm.load(PROXY, BEACON_SLOT)))) == address(r.beacon)
                && PROXY.codehash == address(new BeaconProxy(address(r.beacon), "")).codehash,
            "Unexpected custody or physical deployer proxy"
        );
        r.predecessor = r.beacon.implementation();
        (r.oldFactory,,) = OrgDeployer(PROXY).factories();
        require(
            r.predecessor == DD.computeAddress(DD.computeSalt("OrgDeployer", "v21"))
                && r.predecessor.codehash == 0x913c6be26e9659051aafeb839e860dc219928d1198397b0921355b04768b6ded
                && r.manager.registry().getImplementation("OrgDeployer", "v21") == r.predecessor
                && r.manager.registry().getLatestImplementation("OrgDeployer") == r.predecessor
                && r.oldFactory == DD.computeAddress(DD.computeSalt("GovernanceFactory", "wave-g-v1"))
                && r.oldFactory.codehash == 0x4fad65c0479847235c15f04ffba41f36f7559dcf9a9a26e36ee03dc34475f2f3,
            "Unexpected Wave G predecessor"
        );
    }

    function _stateDigest(Route memory r) private view returns (bytes32 digest) {
        (, address access, address modules) = OrgDeployer(PROXY).factories();
        digest = keccak256(
            abi.encode(access, modules, vm.load(PROXY, bytes32(0)), vm.load(PROXY, BEACON_SLOT), PROXY.balance)
        );
        // Slot zero in the namespace is the intended factory write. The other twelve words
        // include the registry, manager, reentrancy guard, Hats, Paymaster, passkey and ZK pointers.
        for (uint256 i = 1; i <= 12; ++i) {
            digest = keccak256(abi.encode(digest, vm.load(PROXY, bytes32(uint256(FACTORY_SLOT) + i))));
        }
        digest = keccak256(abi.encode(digest, r.orgs.owner(), r.orgs.getOrgIds()));
    }
}
