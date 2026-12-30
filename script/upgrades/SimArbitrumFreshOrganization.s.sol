// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {console2} from "forge-std/console2.sol";
import {RehearseGovernanceFactory} from "./RehearseGovernanceFactory.s.sol";
import {IWaveGAdmin} from "../accessv2/UpgradeWaveG.s.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {ParticipationToken} from "../../src/ParticipationToken.sol";
import {IMembershipAuthority} from "../../src/interfaces/IMembershipAuthority.sol";
import {RoleConfigStructs} from "../../src/libs/RoleConfigStructs.sol";
import {IHybridVotingInit} from "../../src/libs/ModuleDeploymentLib.sol";

/// @notice Isolated compatibility proof. Reset the shared roots after creating the static fork org.
contract SimArbitrumFreshOrganization is RehearseGovernanceFactory {
    OrgRegistry private constant ORGS = OrgRegistry(0x7B023B9566b96616D54935AE8De80579c93f62aC);
    PoaManager private constant MANAGER = PoaManager(0xFF585Fae4A944cD173B19158C6FC5E08980b0815);
    IWaveGAdmin private constant HUB = IWaveGAdmin(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71);
    bytes32 private constant EXISTING = keccak256("poa");
    bytes32 private constant FRESH = keccak256("poa fresh genesis rehearsal");
    bytes32 private constant ERC1967_BEACON = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);

    struct Dependency {
        string name;
        string priorVersion;
        address prior;
        address candidate;
        string version;
    }

    function runFresh(string calldata file, bytes32 digest) external returns (address governor, address executor) {
        require(block.chainid == 42161, "Use the Arbitrum fork");
        vm.activeFork();
        Entry[] memory plan = _plan(file, digest);
        bytes32 legacy = _legacyState();
        uint256 count = ORGS.orgCount();
        require(count == 1 && ORGS.orgIds(0) == EXISTING, "Review current organizations");
        super.run(file, digest);
        Dependency[6] memory deps = _dependencies(plan);
        vm.startPrank(SIGNER);
        _stage(plan);
        for (uint256 i; i < deps.length; ++i) {
            Dependency memory d = deps[i];
            HUB.upgradeBeaconLocal(d.name, d.candidate, d.version);
        }
        vm.stopPrank();
        OrgDeployer.DeploymentParams memory p = _params();
        vm.prank(p.deployerAddress);
        OrgDeployer.DeploymentResult memory fresh = OrgDeployer(PROXY).deployFullOrg(p);
        // The fork's new org pinned the reviewed implementations at birth. Restore the existing
        // organization's exact shared roots and registry selections before either governor is used.
        vm.startPrank(SIGNER);
        for (uint256 i; i < deps.length; ++i) {
            Dependency memory d = deps[i];
            bytes32 typeId = keccak256(bytes(d.name));
            address root = MANAGER.getBeaconById(typeId);
            HUB.adminCall(root, abi.encodeCall(UpgradeableBeacon.upgradeTo, (d.prior)));
            HUB.adminCall(
                address(MANAGER.registry()),
                abi.encodeCall(ImplementationRegistry.setLatestVersion, (d.name, d.priorVersion))
            );
            require(
                MANAGER.getCurrentImplementationById(typeId) == d.prior
                    && MANAGER.registry().getLatestImplementation(d.name) == d.prior,
                "Shared predecessor was not restored"
            );
            if (typeId == keccak256("OrgRegistry")) continue; // shared singleton
            address proxy = ORGS.proxyOf(FRESH, typeId);
            SwitchableBeacon beacon = SwitchableBeacon(address(uint160(uint256(vm.load(proxy, ERC1967_BEACON)))));
            require(
                beacon.owner() == fresh.executor && beacon.mode() == SwitchableBeacon.Mode.Static
                    && beacon.implementation() == d.candidate,
                "New org did not pin reviewed implementation"
            );
        }
        vm.stopPrank();
        require(ORGS.orgCount() == count + 1 && _legacyState() == legacy, "Existing governance changed");
        (address registered,, bool bootstrap, bool exists) = ORGS.orgOf(FRESH);
        Executor e = Executor(payable(fresh.executor));
        require(
            exists && !bootstrap && registered == address(e) && e.owner() == address(0)
                && e.allowedCaller() == fresh.hybridVoting && e.membershipAuthority() == fresh.membershipAuthority,
            "Genesis custody incomplete"
        );
        address[] memory voters = p.roles[0].distribution.additionalWearers;
        IMembershipAuthority authority = IMembershipAuthority(fresh.membershipAuthority);
        uint256 seat = ORGS.getRoleHat(FRESH, 0);
        require(!authority.paused() && authority.memberCount(seat) == voters.length, "Unexpected electorate");
        for (uint256 i; i < voters.length; ++i) {
            require(authority.isMember(seat, voters[i]), "Missing seat");
        }
        _ballot(fresh, voters);
        require(_legacyState() == legacy, "Existing governance changed during fresh ballot");
        console2.log("Fresh organization members", voters.length);
        console2.log("New-governor ballot passed, existing shared implementations restored");
        return (fresh.hybridVoting, fresh.executor);
    }

    function _dependencies(Entry[] memory plan) private view returns (Dependency[6] memory deps) {
        string[6] memory names = [
            "Executor",
            "HybridVoting",
            "DirectDemocracyVoting",
            "MembershipAuthority",
            "ParticipationToken",
            "OrgRegistry"
        ];
        string[6] memory versions = ["v6", "v14", "v14", "v1", "v9", "v2"];
        for (uint256 i; i < deps.length; ++i) {
            bytes32 typeId = keccak256(bytes(names[i]));
            address prior = MANAGER.getCurrentImplementationById(typeId);
            require(
                prior == MANAGER.registry().getImplementation(names[i], versions[i])
                    && prior == MANAGER.registry().getLatestImplementation(names[i]),
                "Unexpected prior dependency"
            );
            for (uint256 j; j < plan.length; ++j) {
                if (keccak256(bytes(plan[j].name)) != typeId) continue;
                require(plan[j].isRegisteredType && deps[i].candidate == address(0), "Invalid plan entry");
                deps[i] = Dependency(names[i], versions[i], prior, plan[j].predicted, plan[j].version);
            }
            require(deps[i].candidate != address(0), "Missing dependency");
        }
    }

    function _legacyState() private view returns (bytes32) {
        HybridVoting g = HybridVoting(ORGS.proxyOf(EXISTING, keccak256("HybridVoting")));
        Executor e = Executor(payable(ORGS.proxyOf(EXISTING, keccak256("Executor"))));
        return keccak256(
            abi.encode(
                address(g),
                g.executor(),
                g.membershipAuthority(),
                g.getClasses(),
                g.proposalsCount(),
                g.thresholdPct(),
                g.quorum(),
                g.paused(),
                address(e),
                e.allowedCaller(),
                e.owner()
            )
        );
    }

    function _params() private pure returns (OrgDeployer.DeploymentParams memory p) {
        p.orgId = FRESH;
        p.orgName = "Fork organization";
        p.registryAddr = 0x01A13c92321E9CA2C02577b92A4F8d2FDC4d8513;
        p.deployerAddress = address(uint160(uint256(keccak256("fork only founder"))));
        p.hybridThresholdPct = 67;
        p.ddThresholdPct = 67;
        p.hybridQuorum = 2;
        p.ddQuorum = 2;
        p.roles = new RoleConfigStructs.RoleConfig[](1);
        p.roles[0].name = "Governance seat";
        p.roles[0].canVote = true;
        p.roles[0].maxMembers = 3;
        p.roles[0].distribution.additionalWearers = new address[](3);
        for (uint256 i; i < 3; ++i) {
            p.roles[0].distribution.additionalWearers[i] =
                address(uint160(uint256(keccak256(abi.encode("fork only seat", i)))));
        }
        p.hybridClasses = new IHybridVotingInit.ClassConfig[](1);
        p.hybridClasses[0].strategy = IHybridVotingInit.ClassStrategy.DIRECT;
        p.hybridClasses[0].slicePct = 100;
        p.roleAssignments.hybridProposalCreatorRolesBitmap = 1;
        p.roleAssignments.ddVotingRolesBitmap = 1;
        p.roleAssignments.ddCreatorRolesBitmap = 1;
        p.roleAssignments.tokenMemberRolesBitmap = 1;
        p.paymasterConfig.operatorRoleIndex = type(uint256).max;
    }

    function _ballot(OrgDeployer.DeploymentResult memory fresh, address[] memory voters) private {
        HybridVoting g = HybridVoting(fresh.hybridVoting);
        ParticipationToken token = ParticipationToken(fresh.participationToken);
        string memory name = "Fresh genesis ballot passed";
        bytes32 result = keccak256(abi.encode(name));
        require(
            g.thresholdPct() == 67 && g.quorum() == 2 && !g.paused() && keccak256(abi.encode(token.name())) != result,
            "Unexpected governance config"
        );
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = IExecutor.Call(
            fresh.executor,
            0,
            abi.encodeCall(
                Executor.callWithPostcondition,
                (
                    address(token),
                    abi.encodeCall(token.setName, (name)),
                    Executor.WriteResult.ExactHash,
                    keccak256(""),
                    abi.encodeWithSignature("name()"),
                    result
                )
            )
        );
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(voters[0]);
        g.createProposal("Fresh org token name", keccak256(bytes(name)), 10, 2, batches, new uint256[](0));
        uint256 id = g.proposalsCount() - 1;
        uint8[] memory options = new uint8[](1);
        uint8[] memory weights = new uint8[](1);
        weights[0] = 100;
        for (uint256 i; i < 2; ++i) {
            vm.prank(voters[i]);
            g.vote(id, options, weights);
        }
        vm.warp(g.proposalEndTimestamp(id) + 1);
        (uint256 winner, bool valid) = g.announceWinner(id);
        require(valid && winner == 0 && keccak256(abi.encode(token.name())) == result, "Fresh ballot failed to execute");
    }
}
