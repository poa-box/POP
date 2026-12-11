// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {BudgetLib} from "../src/libs/BudgetLib.sol";
import {TaskManager} from "../src/TaskManager.sol";
import {IMembershipAuthority} from "../src/interfaces/IMembershipAuthority.sol";

/// @dev Populates only fields present before per-project funding was introduced.
contract LegacyTaskState {
    constructor(address governor, address bounty) {
        bytes32 slot = keccak256("poa.taskmanager.storage");
        TaskManager.Layout storage l;
        assembly { l.slot := slot }
        bytes32 project = bytes32(uint256(7));
        l.executor = governor;
        l.nextTaskId = 2;
        l._projects[bytes32(uint256(8))].exists = true;
        l._projects[project].exists = true;
        l._projects[project].spent = 2;
        l._projects[project].bountyBudgets[bounty].cap = 10;
        l._projects[project].bountyBudgets[bounty].spent = 8;
        for (uint256 i; i < 2; ++i) {
            TaskManager.Task storage t = l._tasks[i];
            t.projectId = project;
            t.payout = 1;
            t.bountyToken = bounty;
            t.bountyPayout = 4;
        }
        l._tasks[1].status = TaskManager.Status.COMPLETED;
    }
}

contract TaskManagerMigrationTest is Test {
    function testReconcilesOnlyOpenLegacyTasksAndRequiresExplicitAllocation() public {
        address bounty = makeAddr("bounty");
        bytes32 project = bytes32(uint256(7));
        address legacy = address(new LegacyTaskState(address(this), bounty));
        vm.etch(legacy, address(new TaskManager()).code);
        TaskManager manager = TaskManager(legacy);
        address authority = makeAddr("authority");
        vm.mockCall(authority, abi.encodeWithSelector(IMembershipAuthority.hasPerm.selector), abi.encode(uint256(0)));
        manager.setMembershipAuthority(authority);
        vm.expectRevert(TaskManager.BountyAccountingPending.selector);
        manager.cancelTask(0);

        manager.reconcileBountyReserves(1);
        (uint256 reserved, bool ready) = manager.bountyReserves(bounty);
        assertEq(reserved, 4);
        assertFalse(ready);
        manager.reconcileBountyReserves(1);
        manager.reconcileBountyReserves(100);
        (reserved, ready) = manager.bountyReserves(bounty);
        assertEq(reserved, 4);
        assertTrue(ready);
        (uint256 allocated, uint256 committed,) = manager.projectBountyFunding(project, bounty);
        assertEq(allocated, 0);
        assertEq(committed, 4);

        vm.expectRevert(TaskManager.BudgetApprovalRequired.selector);
        manager.setProjectBountyFunding(project, bounty, 4);
        manager.setConfig(TaskManager.ConfigKey.BOUNTY_CAP, abi.encode(project, bounty, 10));
        vm.mockCall(bounty, abi.encodeWithSignature("balanceOf(address)", legacy), abi.encode(uint256(3)));
        vm.expectRevert(BudgetLib.BudgetExceeded.selector);
        manager.setProjectBountyFunding(project, bounty, 4);
        vm.mockCall(bounty, abi.encodeWithSignature("balanceOf(address)", legacy), abi.encode(uint256(4)));
        bytes32 other = bytes32(uint256(8));
        manager.setConfig(TaskManager.ConfigKey.BOUNTY_CAP, abi.encode(other, bounty, 10));
        vm.expectRevert(BudgetLib.BudgetExceeded.selector);
        manager.setProjectBountyFunding(other, bounty, 1);
        manager.setProjectBountyFunding(project, bounty, 4);
        manager.cancelTask(0);
        (allocated, committed,) = manager.projectBountyFunding(project, bounty);
        assertEq(allocated, 4);
        assertEq(committed, 0);
        vm.mockCall(bounty, abi.encodeWithSignature("balanceOf(address)", legacy), abi.encode(uint256(8)));
        manager.setProjectBountyFunding(other, bounty, 4);
        vm.mockCall(bounty, abi.encodeWithSignature("balanceOf(address)", legacy), abi.encode(uint256(2)));
        manager.setProjectBountyFunding(other, bounty, 0);
        manager.setProjectBountyFunding(project, bounty, 2);
        uint256 total;
        (allocated,, total) = manager.projectBountyFunding(project, bounty);
        assertEq(allocated, 2);
        assertEq(total, 2);
    }
}
