// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.30;

import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GovernorSchedule} from "../helpers/GovernorSchedule.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {GovernanceFactory} from "../../src/factories/GovernanceFactory.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";

abstract contract ForkHybridBallot is Script {
    function _ballot(
        HybridVoting governor,
        address executor,
        address creator,
        address[] memory voters,
        IExecutor.Call[] memory batch,
        string memory title
    ) internal returns (bytes memory data) {
        IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
        options[0] = batch;
        uint32 minutesDuration = GovernorSchedule.voteMinutes(address(governor), 10);
        data = abi.encodeCall(
            governor.createProposal,
            (bytes(title), keccak256(abi.encode(batch)), minutesDuration, uint8(2), options, new uint256[](0))
        );
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 id = governor.proposalsCount();
        vm.prank(creator);
        (bool ok, bytes memory reason) = address(governor).call(data);
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }

        uint8[] memory index = new uint8[](1);
        uint8[] memory weight = new uint8[](1);
        weight[0] = 100;
        for (uint256 i; i < voters.length; ++i) {
            vm.prank(voters[i]);
            try governor.vote(id, index, weight) {} catch {} // proposer-only witnesses may have no votes
        }
        (uint256 earliest,) = GovernorSchedule.executionWindow(address(governor), id);
        vm.warp(earliest);
        vm.recordLogs();
        (uint256 winner, bool valid) = governor.announceWinner(id);
        require(valid && winner == 0, "action failed quorum or support");
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            VmSafe.Log memory entry = logs[i];
            if (
                entry.emitter == executor && entry.topics.length == 2
                    && entry.topics[0] == keccak256("BatchExecuted(uint256,uint256)") && uint256(entry.topics[1]) == id
                    && abi.decode(entry.data, (uint256)) == batch.length
            ) return data;
        }
        revert("action batch did not execute");
    }
}

/// @notice Rehearse an org-owned HybridVoting beacon pin, atomically validate the electorate, then
/// prove the new governor can pass a benign full ballot. Returns the old governor's proposal calldata.
contract RehearseVotingCutover is ForkHybridBallot {
    bytes32 private constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);

    function run() external returns (bytes memory proposalCalldata) {
        HybridVoting governor = HybridVoting(vm.envAddress("CUTOVER_GOVERNOR"));
        address creator = vm.envAddress("CUTOVER_CREATOR");
        address[] memory voters = vm.envAddress("CUTOVER_WITNESSES", ",");
        address executor = governor.executor();
        require(Executor(payable(executor)).allowedCaller() == address(governor), "unexpected governor");
        SwitchableBeacon beacon = SwitchableBeacon(address(uint160(uint256(vm.load(address(governor), BEACON_SLOT)))));
        require(beacon.owner() == executor, "org cannot pin governor beacon");
        address implementation = _reviewed("CUTOVER_IMPL", "CUTOVER_IMPL_HASH");
        address guard = _reviewed("CUTOVER_FACTORY", "CUTOVER_FACTORY_HASH");
        address authority = vm.envAddress("CUTOVER_AUTHORITY");
        bytes memory encodedClasses = vm.envOr("CUTOVER_CLASSES", bytes(""));
        IExecutor.Call[] memory batch = new IExecutor.Call[](encodedClasses.length == 0 ? 3 : 4);
        batch[0] = IExecutor.Call(address(beacon), 0, abi.encodeCall(beacon.pin, (implementation)));
        batch[1] = IExecutor.Call(address(governor), 0, abi.encodeCall(governor.setMembershipAuthority, (authority)));
        if (encodedClasses.length > 0) {
            HybridVoting.ClassConfig[] memory classes = abi.decode(encodedClasses, (HybridVoting.ClassConfig[]));
            batch[2] = IExecutor.Call(address(governor), 0, abi.encodeCall(governor.setClasses, (classes)));
        }
        // If validation fails the pin, pointer change and class changes all roll back together.
        batch[batch.length - 1] =
            IExecutor.Call(guard, 0, abi.encodeCall(GovernanceFactory.validateElectorate, (address(governor), voters)));
        proposalCalldata = _ballot(governor, executor, creator, voters, batch, "Adopt reviewed voting policy");
        require(
            beacon.mode() == SwitchableBeacon.Mode.Static && beacon.implementation() == implementation,
            "reviewed implementation not active"
        );

        IExecutor.Call[] memory benign = new IExecutor.Call[](1);
        benign[0] = IExecutor.Call(
            address(governor),
            0,
            abi.encodeCall(governor.setConfig, (HybridVoting.ConfigKey.THRESHOLD, abi.encode(governor.thresholdPct())))
        );
        _ballot(governor, executor, creator, voters, benign, "Verify voting continuity");
    }

    function _reviewed(string memory addressKey, string memory hashKey) private view returns (address target) {
        target = vm.envAddress(addressKey);
        require(target.code.length > 0 && target.codehash == vm.envBytes32(hashKey), "reviewed runtime mismatch");
    }
}
