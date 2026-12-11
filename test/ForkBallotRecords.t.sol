// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ForkBallotRecords, RehearseGovernorFleet} from "../script/upgrades/RehearseGovernanceBlockers.s.sol";
import {ActivateVotingGnosisWithTest6Reproposal} from "../script/upgrades/ActivateProtocolVoting.s.sol";
import {HybridVoting} from "../src/HybridVoting.sol";
import {IExecutor} from "../src/Executor.sol";

contract BallotInventoryFixture is ForkBallotRecords {
    function seed(uint64 deadline, uint32 voters, uint256 power) external {
        HybridVoting.Layout storage h;
        bytes32 slot = keccak256("poa.hybridvoting.v2.storage");
        assembly ("memory-safe") { h.slot := slot }
        HybridVoting.Proposal storage p = h._proposals.push();
        p.endTimestamp = deadline;
        p.voterCount = voters;
        p.classTotalsRaw.push(power);
        p.classesSnapshot.push();
        p.batches.push().push(IExecutor.Call(address(this), 0, ""));
    }
}

contract ForkBallotRecordsTest is Test {
    function testOnlyClosedZeroVoteV14RecordsQualify() public {
        vm.warp(1_000);
        BallotInventoryFixture fixture = new BallotInventoryFixture();
        fixture.seed(999, 0, 0);
        fixture.seed(1_000, 0, 0);
        fixture.seed(1_001, 0, 0);
        fixture.seed(999, 1, 1);
        fixture.seed(999, 0, 1);
        fixture.seed(999, 1, 0);
        (uint256 total, ForkBallotRecords.Record[] memory records) = fixture.inventory(true, true);
        assertEq(total, 6);
        assertEq(records.length, total);
        for (uint256 i; i < total; ++i) {
            assertEq(records[i].id, i);
            assertEq(records[i].closedWithoutVotes, i == 0);
        }
        (, records) = fixture.inventory(true, false);
        for (uint256 i; i < total; ++i) {
            assertFalse(records[i].closedWithoutVotes);
        }
    }
}

contract Test6DispositionFixture is ActivateVotingGnosisWithTest6Reproposal {
    function onlyTest6(uint256 count, address governor, uint256 id) external pure returns (bool) {
        RehearseGovernorFleet.Counts memory c;
        c.pendingBinding = count;
        c.lastPendingBallot = keccak256(abi.encode(governor, id));
        return _isOnlyTest6Proposal40(c);
    }
}

contract Test6ReproposalGateTest is Test {
    function testOnlyTheSingleIdentifiedBallotQualifies() public {
        Test6DispositionFixture gate = new Test6DispositionFixture();
        address test6 = 0xF642DdE77848dC195c8089F4042A311Ed650d7a6;
        assertTrue(gate.onlyTest6(1, test6, 40));
        assertFalse(gate.onlyTest6(2, test6, 40));
        assertFalse(gate.onlyTest6(1, test6, 41));
        assertFalse(gate.onlyTest6(1, address(1), 40));
        assertFalse(gate.onlyTest6(0, test6, 40));
    }
}
