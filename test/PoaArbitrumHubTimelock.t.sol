// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ProtocolTimelock, PoaArbitrumHubTimelock, POA_ARBITRUM_EXECUTOR} from "../src/ProtocolTimelock.sol";
import {PoaManagerHub} from "../src/crosschain/PoaManagerHub.sol";
import {ProtocolCustody} from "../script/helpers/ProtocolCustody.sol";
import {ReviewedRelease} from "../script/helpers/ReviewedRelease.sol";

contract PoaArbitrumHubTimelockTest is Test {
    function setUp() public {
        vm.chainId(42161);
        vm.etch(POA_ARBITRUM_EXECUTOR, hex"00");
    }

    function testConstructorIsLimitedToArbitrumExecutorAndKeepsMinimumDelay() public {
        vm.expectRevert(ProtocolTimelock.InvalidPolicy.selector);
        new ProtocolTimelock(POA_ARBITRUM_EXECUTOR, POA_ARBITRUM_EXECUTOR, 2 days);
        vm.expectRevert(ProtocolTimelock.InvalidPolicy.selector);
        new PoaArbitrumHubTimelock(2 days - 1);
        vm.chainId(100);
        vm.expectRevert(ProtocolTimelock.InvalidPolicy.selector);
        new PoaArbitrumHubTimelock(2 days);
        vm.chainId(42161);
        vm.etch(POA_ARBITRUM_EXECUTOR, "");
        vm.expectRevert(ProtocolTimelock.InvalidPolicy.selector);
        new PoaArbitrumHubTimelock(2 days);
    }

    function testOnlyExecutorSchedulesAndCancels() public {
        ProtocolTimelock controller = new PoaArbitrumHubTimelock(2 days);
        bytes32 proposer = controller.PROPOSER_ROLE();
        bytes32 canceller = controller.CANCELLER_ROLE();
        bytes32 id = controller.hashOperation(address(this), 1, "", 0, 0);
        ProtocolCustody.verifyArbitrumHub(address(controller), 2 days, address(controller).codehash);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), proposer)
        );
        controller.schedule(address(this), 1, "", 0, 0, 2 days);
        vm.prank(POA_ARBITRUM_EXECUTOR);
        controller.schedule(address(this), 1, "", 0, 0, 2 days);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), canceller)
        );
        controller.cancel(id);
        vm.prank(POA_ARBITRUM_EXECUTOR);
        controller.cancel(id);
        assertFalse(controller.isOperation(id));
        vm.expectRevert(ProtocolTimelock.InvalidPolicy.selector);
        controller.updateDelay(1);
    }

    function testPermissionlessCheckedHandoffAndReviewedReleaseUseSameController() public {
        ProtocolTimelock controller = new PoaArbitrumHubTimelock(2 days);
        PoaManagerHub hub = new PoaManagerHub(address(this), address(this));
        hub.transferOwnership(address(controller));
        bytes memory acceptance = ProtocolCustody.ownershipAcceptance(hub, address(controller));
        vm.prank(POA_ARBITRUM_EXECUTOR);
        controller.schedule(address(controller), 0, acceptance, 0, 0, 2 days);
        vm.expectPartialRevert(TimelockController.TimelockUnexpectedOperationState.selector);
        controller.execute(address(controller), 0, acceptance, 0, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        controller.execute(address(controller), 0, acceptance, 0, 0);
        assertEq(hub.owner(), address(controller));

        vm.setEnv("EXPECTED_GOVERNANCE_EXECUTION_AT", vm.toString(vm.getBlockTimestamp()));
        vm.setEnv("RELEASE_SALT", vm.toString(keccak256("unit test Hub pause")));
        (address target, bytes memory scheduleData, bytes memory executeData) =
            ReviewedRelease.preparation(hub, abi.encodeCall(hub.setPaused, (true)), type(uint64).max, 0);
        assertEq(target, address(controller));
        vm.prank(POA_ARBITRUM_EXECUTOR);
        (bool scheduled,) = target.call(scheduleData);
        assertTrue(scheduled);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        (bool executed,) = target.call(executeData);
        assertTrue(executed);
        assertTrue(hub.paused());
    }

    function testExpiredOperationCannotExecute() public {
        ProtocolTimelock controller = new PoaArbitrumHubTimelock(2 days);
        vm.prank(POA_ARBITRUM_EXECUTOR);
        controller.schedule(address(this), 1, "", 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days + 7 days + 1);
        vm.expectRevert(ProtocolTimelock.ExpiredOperation.selector);
        controller.execute(address(this), 1, "", 0, 0);
    }
}
