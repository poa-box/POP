// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HandoffBallotReader} from "../script/deploy/SuccessorHubHandoff.s.sol";
import {HybridVoting} from "../src/HybridVoting.sol";
import {BallotPolicy} from "../src/libs/BallotPolicy.sol";
import {IExecutor} from "../src/Executor.sol";

contract HandoffBallotFixture is HandoffBallotReader {
    function add(address controller, bytes memory schedule, uint64 end, uint64 expiry, bool closed) external {
        HybridVoting.Layout storage layout;
        bytes32 slot = keccak256("poa.hybridvoting.v2.storage");
        assembly ("memory-safe") { layout.slot := slot }
        uint256 id = layout._proposals.length;
        HybridVoting.Proposal storage proposal = layout._proposals.push();
        proposal.batches.push().push(IExecutor.Call(controller, 0, schedule));
        proposal.batches.push();
        proposal.endTimestamp = end;
        proposal.executed = closed;
        BallotPolicy.Snapshot storage policy = BallotPolicy.layout().snapshots[id];
        policy.binding = true;
        policy.executableAfter = end + 1;
        policy.expiresAt = expiry;
    }
}

contract SuccessorHubBallotsTest is Test {
    function testExactMinedBallotSelectedForEachPhase() external {
        vm.warp(100);
        HandoffBallotFixture reader = new HandoffBallotFixture();
        address controller = makeAddr("controller");
        bytes memory schedule = abi.encode("reviewed operation");
        reader.add(controller, schedule, 50, 0, true);
        reader.add(controller, schedule, 60, 80, false);
        reader.add(makeAddr("different controller"), schedule, 110, 0, false);
        reader.add(controller, abi.encode("different operation"), 110, 0, false);
        reader.add(controller, schedule, 90, 120, false);
        reader.add(controller, schedule, 105, 130, false);
        reader.add(controller, schedule, 110, 135, false);

        (uint256 id,,) = reader.find(keccak256(schedule), controller, address(this), false);
        assertEq(id, 5, "vote on the earliest open matching ballot");
        (id,,) = reader.find(keccak256(schedule), controller, address(this), true);
        assertEq(id, 4, "finalize the earliest executable matching ballot");
        (id,,) = reader.find(keccak256("unrelated"), controller, address(this), false);
        assertEq(id, type(uint256).max, "reject unmatched operations");
    }
}
