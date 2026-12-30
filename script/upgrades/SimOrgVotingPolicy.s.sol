// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {ParticipationToken} from "../../src/ParticipationToken.sol";
import {BallotPolicy} from "../../src/libs/BallotPolicy.sol";
import {ModuleTypes} from "../../src/libs/ModuleTypes.sol";
import {RehearseGovernorFleet} from "./RehearseGovernanceBlockers.s.sol";
import {ProtocolSecuritySimulation, SECURITY_PLAN, SECURITY_PLAN_DIGEST} from "./UpgradeProtocolSecurity.s.sol";

/// @notice Fork proof for Poa and DCP using their registered proxies, installed settings and existing voters.
contract SimOrgVotingPolicy is ProtocolSecuritySimulation {
    function run() external {
        require(vm.isContext(VmSafe.ForgeContext.ScriptDryRun), "fork simulation only");
        vm.activeFork();
        bool poa = block.chainid == 42161;
        require(poa || block.chainid == 100, "unexpected chain");
        OrgRegistry registry =
            OrgRegistry(poa ? 0x7B023B9566b96616D54935AE8De80579c93f62aC : 0x3744b372abc41589226313F2bB1dB3aCAa22A854);
        bytes32 org =
            poa ? keccak256("poa") : bytes32(0x3721271eb827a52a5adf676136d302efe19c34e72f08e080b07b225eecf27d78);
        HybridVoting gov = HybridVoting(registry.proxyOf(org, ModuleTypes.HYBRID_VOTING_ID));
        ParticipationToken token = ParticipationToken(registry.proxyOf(org, ModuleTypes.PARTICIPATION_TOKEN_ID));
        uint32 quorum = gov.quorum();
        uint8 threshold = gov.thresholdPct();
        require(poa ? quorum <= 1 : quorum == 2, "review changed organization quorum");

        _simulateStaging(_reviewedPlan(block.chainid));
        RehearseGovernorFleet(_scriptHelper("RehearseGovernanceBlockers.s.sol:RehearseGovernorFleet"))
            .checkVotingCutover(SECURITY_PLAN, SECURITY_PLAN_DIGEST);
        address executor = registry.proxyOf(org, ModuleTypes.EXECUTOR_ID);
        require(
            gov.executor() == executor && Executor(payable(executor)).allowedCaller() == address(gov),
            "unexpected governor"
        );
        require(gov.quorum() == quorum && gov.thresholdPct() == threshold, "upgrade changed the organization settings");

        (uint32 minimum, uint32 review, uint32 window) = gov.bindingTiming();
        require(minimum == 0 && review == 0 && window == 0, "upgrade imposed ballot timing");
        string memory previous = token.name();
        string memory updated = "Fork voting policy check";
        require(keccak256(bytes(previous)) != keccak256(bytes(updated)), "choose a distinct probe");
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = IExecutor.Call(address(token), 0, abi.encodeCall(token.setName, (updated)));
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 id = gov.proposalsCount();
        vm.prank(SIGNER);
        gov.createProposal(
            "Verify organization voting policy", keccak256(abi.encode(batches)), 10, 2, batches, new uint256[](0)
        );
        BallotPolicy.Snapshot memory policy = gov.proposalPolicy(id);
        require(
            policy.binding && policy.quorum == quorum && policy.threshold == threshold, "incorrect proposal snapshot"
        );

        uint8[] memory index = new uint8[](1);
        uint8[] memory weight = new uint8[](1);
        weight[0] = 100;
        uint256 beforeVotes = vm.snapshotState();
        if (!poa) {
            vm.prank(SIGNER);
            gov.vote(id, index, weight);
        }
        uint256 executionTime = uint256(gov.proposalEndTimestamp(id)) + 1;
        require(policy.executableAfter == executionTime && policy.expiresAt == 0, "unexpected execution window");
        vm.warp(executionTime);
        (, bool validWithTooFewVotes) = gov.announceWinner(id);
        require(
            !validWithTooFewVotes && keccak256(bytes(token.name())) == keccak256(bytes(previous)),
            "insufficient turnout executed"
        );
        require(vm.revertToStateAndDelete(beforeVotes), "fork restore failed");

        vm.prank(SIGNER);
        gov.vote(id, index, weight);
        if (!poa) {
            vm.prank(0x442Fc400c23d5eb3B904E07e340117Bb7F5441FB);
            gov.vote(id, index, weight);
        }
        vm.warp(executionTime);
        (uint256 winner, bool valid) = gov.announceWinner(id);
        require(
            valid && winner == 0 && keccak256(bytes(token.name())) == keccak256(bytes(updated)),
            "approved change failed"
        );
        console2.log("Binding support threshold", uint256(policy.threshold));
        console2.log("Executed immediately after the ten-minute vote closed; no expiry");
        console2.log("Stored and snapshotted quorum", uint256(policy.quorum));
        console2.log("Eligible voters that executed the change", poa ? 1 : 2);
    }
}
