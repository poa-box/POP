// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {SECURITY_PLAN, SECURITY_PLAN_DIGEST} from "./UpgradeProtocolSecurity.s.sol";
import {ProtocolExecutorRelease} from "./UpgradeProtocolExecutor.s.sol";
import {VerifySecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {RehearseGovernorFleet} from "./RehearseGovernanceBlockers.s.sol";
import {DCPRecoveryBallot} from "./DCPRecoveryBallot.s.sol";
import {Test6Proposal40Check} from "./ReviewTest6Proposal40.s.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {Executor} from "../../src/Executor.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";

/// @dev This helper only reads the mined recovery ballots and current treasury state.
contract VotingCutoverDCPReceipts is DCPRecoveryBallot {
    function requireRestoration() external {
        _checkRecoveryWiring();
        _checkProposerPermissions(true);
        string[4] memory stages = [string("remove"), "proposers", "quorum", "restore"];
        for (uint256 i; i < stages.length; ++i) {
            (bool found, uint256 id, uint256 created) = _findReviewedHistory(stages[i]);
            if (!found) revert BallotUnavailable(stages[i]);
            History memory h = _history(stages[i], id, created, address(0));
            if (h.outcome != Outcome.Approved) revert ApprovalUnverified(id);
        }
        _checkResult("restore");
    }
}

/// @notice Owner entry points for the installed local controllers after candidate staging.
/// The installed controllers carry one beacon upgrade per transaction. Rerun after an
/// interrupted sequence to recheck current state and skip already active versions.
abstract contract ActivateProtocolVoting is ProtocolExecutorRelease {
    error WrongVotingChain();
    error PendingOwnerTransactions();
    error IncompleteVotingDependencies();
    error VotingFleetBlocked(
        uint256 authorities, uint256 witnesses, uint256 electorates, uint256 pending, uint256 direct
    );
    error VotingRootMismatch(string kind);
    error HelperAddressOccupied();

    bytes32 private constant ROOT_RUNTIME = 0x622db85ee8921a9cb5b87a696140dca7674514aa05ebe8944caccd4da4a152c6;

    struct Component {
        string kind;
        string previousVersion;
        bytes32 previousCodehash;
        string version;
    }

    function _chain() internal pure virtual returns (uint256);

    /// @notice Explicitly activate Executor v7 and MembershipAuthority v2 after the voting preflight.
    function activateDependencies() external {
        _activate(true);
    }

    /// @notice Activate the Direct and Hybrid v15 roots, preserving every organization's settings.
    function run() external {
        _activate(false);
    }

    /// @notice Read back staged candidates, ownership, versions and all active root implementations.
    function verify() public virtual returns (bool) {
        Release memory r = _route();
        Component[5] memory components = _components();
        for (uint256 i; i < components.length; ++i) {
            bool active = _checkRoot(r, components[i]);
            if (i != 4 && !active) revert VotingRootMismatch(components[i].kind);
        }
        _verifyMainGovernor(true);
        return true;
    }

    function _activate(bool dependencies) private {
        Release memory r = _route();
        Component[5] memory components = _components();
        bool[5] memory active;
        for (uint256 i; i < components.length; ++i) {
            active[i] = _checkRoot(r, components[i]);
        }
        if (!dependencies && !(active[0] && active[1])) revert IncompleteVotingDependencies();
        uint256 first = dependencies ? 0 : 2;
        _verifyMainGovernor(active[3]);
        if (active[first] && active[first + 1]) return;

        // Apply all probes, pranks and trial root changes on a disposable local snapshot.
        // Restore it before collecting even the first real owner transaction.
        uint256 snapshot = vm.snapshotState();
        RehearseGovernorFleet.Counts memory c = RehearseGovernorFleet(
                _helper("RehearseGovernanceBlockers.s.sol:RehearseGovernorFleet")
            ).checkVotingCutover(SECURITY_PLAN, SECURITY_PLAN_DIGEST);
        bool hasUnresolvedBallot = _hasUnresolvedBallot(c);
        require(vm.revertToStateAndDelete(snapshot));
        if (
            c.affected == 0 || c.missingAuthority != 0 || c.missingWitnesses != 0 || c.invalidElectorates != 0
                || hasUnresolvedBallot || c.directActive != 0
        ) {
            revert VotingFleetBlocked(
                c.missingAuthority, c.missingWitnesses, c.invalidElectorates, c.pendingBinding, c.directActive
            );
        }
        if (block.chainid == 100) {
            VotingCutoverDCPReceipts(_helper("ActivateProtocolVoting.s.sol:VotingCutoverDCPReceipts"))
                .requireRestoration();
        }
        string memory start = string.concat('["', vm.toString(SIGNER), '","');
        bytes memory confirmed = vm.rpc("eth_getTransactionCount", string.concat(start, 'latest"]'));
        bytes memory pending = vm.rpc("eth_getTransactionCount", string.concat(start, 'pending"]'));
        if (keccak256(confirmed) != keccak256(pending)) revert PendingOwnerTransactions();
        for (uint256 i = first; i < first + 2; ++i) {
            if (active[i]) continue;
            Component memory step = components[i];
            address candidate = DD.computeAddress(DD.computeSalt(step.kind, step.version));
            ReleaseSigner.startBroadcast(vm, SIGNER);
            if (block.chainid == 100) r.controller.upgradeBeaconDirect(step.kind, candidate, step.version);
            else r.controller.upgradeBeaconLocal(step.kind, candidate, step.version);
            vm.stopBroadcast();
            if (!_checkRoot(r, step)) revert VotingRootMismatch(step.kind);
        }
        _verifyMainGovernor(dependencies ? active[3] : true);
    }

    function _hasUnresolvedBallot(RehearseGovernorFleet.Counts memory c) internal virtual returns (bool) {
        return c.pendingBinding != 0;
    }

    function _route() private returns (Release memory r) {
        vm.activeFork();
        if (block.chainid != _chain()) revert WrongVotingChain();
        r = _release();
        bytes32 registryHash = block.chainid == 100
            ? bytes32(0xcb6bb22cf0d4a118bcc26cf30cd1a214b098d1df591bbbadc58a459204d8b78b)
            : bytes32(0x21afe9d7841e1fce20d5a0f75fc52284319ca3026d9159c3975d90b1e2e0bad8);
        PoaManager manager = PoaManager(r.controller.poaManager());
        UpgradeableBeacon registryBeacon = UpgradeableBeacon(manager.getBeaconById(keccak256("ImplementationRegistry")));
        if (
            address(r.versions).codehash != registryHash
                || address(uint160(uint256(vm.load(address(r.versions), BEACON_SLOT)))) != address(registryBeacon)
                || address(registryBeacon).codehash != ROOT_RUNTIME || registryBeacon.owner() != address(manager)
                || registryBeacon.implementation().codehash
                    != 0x7b3f73210a5e36a58fc92decc22410c5cf0f558e4041965978ac19478b2f0ae2
        ) revert WrongDeployment(address(r.versions));
        // Digest of the five canonical root addresses, in _components() order.
        address[5] memory roots;
        Component[5] memory components = _components();
        for (uint256 i; i < roots.length; ++i) {
            roots[i] = manager.getBeaconById(keccak256(bytes(components[i].kind)));
        }
        bytes32 rootsDigest = block.chainid == 100
            ? bytes32(0xce0e73eee7b87d2f71afafbe63d8aa339f406d0258aa642a86e54b615a4d2d15)
            : bytes32(0x44ca2d543608cc5545bee2e1be1d1f2b7f8109fa63ad63e9c656b021168b0a20);
        if (keccak256(abi.encode(roots)) != rootsDigest) revert WrongDeployment(address(manager));
        VerifySecurityCandidateStaging(_helper("StageSecurityCandidates.s.sol:VerifySecurityCandidateStaging"))
            .run(SECURITY_PLAN, SECURITY_PLAN_DIGEST);
    }

    function _verifyMainGovernor(bool upgraded) private view {
        bool home = block.chainid == 42161;
        HybridVoting gov = HybridVoting(
            home ? 0x34aa1bD79a3A5eb5d2B208eb4f091ccF6B1081d5 : 0x1B80CA1EF7F274E141658A666fc12277957bF7A1
        );
        address executor =
            home ? 0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41 : 0x2A01133997abE2a001862cf0B03B22fe958FA4bC;
        UpgradeableBeacon physical = UpgradeableBeacon(address(uint160(uint256(vm.load(address(gov), BEACON_SLOT)))));
        address expected = upgraded
            ? DD.computeAddress(DD.computeSalt("HybridVoting", "v15"))
            : 0x4c679183EF00d0a3DA41aEf789b320e687bdeA1A;
        if (
            gov.executor() != executor || Executor(payable(executor)).allowedCaller() != address(gov)
                || physical.implementation() != expected || gov.quorum() != (home ? 0 : 2) || gov.thresholdPct() != 50
        ) revert VotingRootMismatch("main governor");
    }

    function _components() private pure returns (Component[5] memory components) {
        components[0] = Component("Executor", "v6", V6_HASH, "v7");
        components[1] = Component(
            "MembershipAuthority", "v1", 0x0f422d44b4b0521f935990b09c9386fe976a6531dd3357aecf06b2d7d519e77c, "v2"
        );
        components[2] = Component(
            "DirectDemocracyVoting", "v14", 0x22f50cc86b4d897cebb7d9b406f73e7fdc59424700d3dd2647cd73a818a78c79, "v15"
        );
        components[3] =
            Component("HybridVoting", "v14", 0xaf7c2b7eda7b350b56039e385fce5a6d52edabb538fc038bcb7a3afe4dd1163f, "v15");
        // ParticipationToken v9 already supplies voting checkpoints. The voting release
        // checks it (or separately activated v10) and never changes issuance behavior.
        components[4] = Component(
            "ParticipationToken", "v9", 0x2d5dfb1e0d0b85d6d83110cf1826fbdc2a70f84e8fb8537cfe760884dcce790d, "v10"
        );
    }

    function _checkRoot(Release memory r, Component memory item) private view returns (bool active) {
        PoaManager manager = PoaManager(r.controller.poaManager());
        UpgradeableBeacon root = UpgradeableBeacon(manager.getBeaconById(keccak256(bytes(item.kind))));
        address current = root.implementation();
        address previous = r.versions.getImplementation(item.kind, item.previousVersion);
        address candidate = DD.computeAddress(DD.computeSalt(item.kind, item.version));
        if (
            address(root).codehash != ROOT_RUNTIME || root.owner() != address(manager)
                || previous != DD.computeAddress(DD.computeSalt(item.kind, item.previousVersion))
                || previous.codehash != item.previousCodehash
                || current != r.versions.getLatestImplementation(item.kind)
        ) revert VotingRootMismatch(item.kind);
        if (current == candidate) {
            if (r.versions.getImplementation(item.kind, item.version) != candidate) {
                revert VotingRootMismatch(item.kind);
            }
            return true;
        }
        if (current != previous) revert VotingRootMismatch(item.kind);
        (bool found, bytes memory reason) = address(r.versions)
            .staticcall(abi.encodeCall(ImplementationRegistry.getImplementation, (item.kind, item.version)));
        if (found || reason.length != 4 || bytes4(reason) != ImplementationRegistry.VersionUnknown.selector) {
            revert VotingRootMismatch(item.kind);
        }
    }

    function _helper(string memory artifact) private returns (address local) {
        local = address(uint160(uint256(keccak256(abi.encode("poa.voting.release.local", artifact)))));
        if (local.code.length != 0 || vm.getNonce(local) != 0 || local.balance != 0) revert HelperAddressOccupied();
        bytes memory code = vm.getDeployedCode(artifact);
        if (code.length == 0) revert HelperAddressOccupied();
        vm.etch(local, code);
        vm.allowCheatcodes(local);
    }
}

contract ActivateVotingArbitrum is ActivateProtocolVoting {
    function _chain() internal pure override returns (uint256) {
        return 42161;
    }
}

contract ActivateVotingGnosis is ActivateProtocolVoting {
    function _chain() internal pure override returns (uint256) {
        return 100;
    }
}

/// @notice Activate the Gnosis voting release, allowing only the identified Test6 ballot to require reproposal.
/// The four broadcast controller calls are identical to the strict release. No Test6 call is broadcast.
contract ActivateVotingGnosisWithTest6Reproposal is ActivateVotingGnosis, Test6Proposal40Check {
    function _isOnlyTest6Proposal40(RehearseGovernorFleet.Counts memory c) internal pure returns (bool) {
        return c.pendingBinding == 1 && c.lastPendingBallot == keccak256(abi.encode(address(GOVERNOR), ID));
    }

    function _hasUnresolvedBallot(RehearseGovernorFleet.Counts memory c) internal override returns (bool) {
        if (!_isOnlyTest6Proposal40(c)) return c.pendingBinding != 0;
        _checkTest6Creation();
        _requireOriginalAllowlist();
        _requireTest6Reproposal();
        return false;
    }

    function verify() public override returns (bool) {
        super.verify();
        _checkTest6Proposal40();
        return true;
    }
}
