// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {GovernorSchedule} from "../helpers/GovernorSchedule.sol";
import {console2} from "forge-std/console2.sol";
import {SimExecutorUpgrade} from "./UpgradeProtocolExecutor.s.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {ParticipationToken} from "../../src/ParticipationToken.sol";
import {ModuleTypes} from "../../src/libs/ModuleTypes.sol";

/// @notice Fork-only rehearsal of the installed Arbitrum Poa governor voting through the upgraded
/// Executor. Witnesses are existing members from RoleGranted logs at block 500710661.
contract SimArbitrumExecutorBallot is SimExecutorUpgrade {
    address private constant SECOND_VOTER = 0x6d10f2A406059f1a6cfb44d59AdB6FBdde8F7f35;
    bytes32 private constant EXECUTED = keccak256("ProposalExecuted(uint256,uint256,uint256)");

    function run() public override returns (address candidate, uint256 following) {
        require(block.chainid == 42161, "Arbitrum One fork required");
        (candidate, following) = super.run();

        Release memory r = _release();
        bytes32 org = keccak256("poa");
        HybridVoting governor = HybridVoting(r.orgs.getOrgContract(org, ModuleTypes.HYBRID_VOTING_ID));
        ParticipationToken token = ParticipationToken(r.orgs.getOrgContract(org, ModuleTypes.PARTICIPATION_TOKEN_ID));
        address executor = r.orgs.getOrgContract(org, ModuleTypes.EXECUTOR_ID);
        require(governor.executor() == executor && Executor(payable(executor)).allowedCaller() == address(governor));
        string memory forkName = "Poa fork rehearsal";
        bytes32 resultHash = keccak256(abi.encode(forkName));
        require(keccak256(abi.encode(token.name())) != resultHash, "Expected a distinct name");

        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = IExecutor.Call(
            executor,
            0,
            abi.encodeCall(
                Executor.callWithPostcondition,
                (
                    address(token),
                    abi.encodeCall(token.setName, (forkName)),
                    Executor.WriteResult.ExactHash,
                    keccak256(""),
                    abi.encodeWithSignature("name()"),
                    resultHash
                )
            )
        );
        uint256 id = governor.proposalsCount();
        uint32 minutesDuration = GovernorSchedule.voteMinutes(address(governor), 10);
        vm.prank(SIGNER);
        governor.createProposal(
            "Fork: check Executor", keccak256("Poa fork rehearsal"), minutesDuration, 2, batches, new uint256[](0)
        );

        uint8[] memory options = new uint8[](1);
        uint8[] memory weights = new uint8[](1);
        weights[0] = 100;
        vm.prank(SIGNER);
        governor.vote(id, options, weights);
        vm.prank(SECOND_VOTER);
        governor.vote(id, options, weights);
        (uint256 earliest,) = GovernorSchedule.executionWindow(address(governor), id);
        vm.warp(earliest);
        vm.recordLogs();
        (uint256 winner, bool valid) = governor.announceWinner(id);
        require(valid && winner == 0 && keccak256(abi.encode(token.name())) == resultHash, "Action did not take effect");
        _requireExecutionEvent(vm.getRecordedLogs(), address(governor), id);
        console2.log("Hybrid proposal finalized with checked token name change", id);
    }

    function _requireExecutionEvent(Vm.Log[] memory logs, address governor, uint256 id) private pure {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (
                entry.emitter == governor && entry.topics.length == 3 && entry.topics[0] == EXECUTED
                    && entry.topics[1] == bytes32(id) && entry.topics[2] == 0 && abi.decode(entry.data, (uint256)) == 1
            ) return;
        }
        revert("Missing ProposalExecuted");
    }
}
