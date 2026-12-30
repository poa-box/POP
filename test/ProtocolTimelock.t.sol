// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {ProtocolTimelock} from "../src/ProtocolTimelock.sol";
import {ProtocolCustody} from "../script/helpers/ProtocolCustody.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {PoaManagerHub} from "../src/crosschain/PoaManagerHub.sol";
import {RemoteCommand} from "../src/crosschain/RemoteCommand.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

contract HandoffTarget is Ownable2Step {
    constructor() Ownable(msg.sender) {}
}

contract ProtocolTimelockTest is Test {
    function testHandoffRequiresHubToOwnAndUseTheExpectedManager() public {
        PoaManager intended = new PoaManager(address(0));
        PoaManager other = new PoaManager(address(0));
        PoaManagerHub hub = new PoaManagerHub(address(intended), address(this));
        assertFalse(ProtocolCustody.manages(hub, intended));
        other.transferOwnership(address(hub));
        assertFalse(ProtocolCustody.manages(hub, other));
        intended.transferOwnership(address(hub));
        assertTrue(ProtocolCustody.manages(hub, intended));
    }

    function testHandoffThroughMaturedGovernanceOperation() public {
        address proposer = makeAddr("organization");
        address guardian = makeAddr("canceller");
        ProtocolTimelock controller = new ProtocolTimelock(proposer, guardian, 2 days);
        HandoffTarget target = new HandoffTarget();
        target.transferOwnership(address(controller));
        bytes memory data = ProtocolCustody.ownershipAcceptance(target, address(controller));
        vm.prank(proposer);
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        assertEq(target.owner(), address(this));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        controller.execute(address(controller), 0, data, 0, 0);
        assertEq(target.owner(), address(controller));
        assertEq(target.pendingOwner(), address(0));
        assertFalse(controller.hasRole(controller.DEFAULT_ADMIN_ROLE(), address(this)));
        assertTrue(controller.hasRole(controller.CANCELLER_ROLE(), guardian));
    }

    function testImmutableRolePolicyRejectsUnexpectedStoredGrants() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        address outsider = makeAddr("outsider");
        // OZ AccessControl._roles is slot zero. Seed raw entries to exercise runtime policy
        // independently of constructor provenance or the grantRole setter.
        bytes32[4] memory roles = [
            controller.PROPOSER_ROLE(),
            controller.CANCELLER_ROLE(),
            controller.EXECUTOR_ROLE(),
            controller.DEFAULT_ADMIN_ROLE()
        ];
        for (uint256 i; i < roles.length; ++i) {
            bytes32 roleSlot = keccak256(abi.encode(roles[i], uint256(0)));
            bytes32 memberSlot = keccak256(abi.encode(outsider, roleSlot));
            vm.store(address(controller), memberSlot, bytes32(uint256(1)));
            assertFalse(controller.hasRole(roles[i], outsider));
        }
        assertEq(controller.governanceProposer(), address(this));
    }

    function testFalseReturnDoesNotCompleteOperation() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(this);
        action.runtimeHash = address(this).codehash;
        action.data = abi.encodeCall(this.reportFalse, ());
        action.returnHash = keccak256(abi.encode(false));
        action.beforeChecks = ProtocolCustody.check(address(this), action.data, action.returnHash);
        action.afterChecks = action.beforeChecks;
        bytes memory data = abi.encodeCall(controller.callChecked, (action));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(ProtocolTimelock.UnexpectedReturn.selector);
        controller.execute(address(controller), 0, data, 0, 0);
        assertTrue(controller.isOperationReady(controller.hashOperation(address(controller), 0, data, 0, 0)));
    }

    function reportFalse() external pure returns (bool) {
        return false;
    }

    function testNativeTransferAndCodeRequirement() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        address payee = makeAddr("payee");
        controller.schedule(payee, 1 ether, "", 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.deal(address(controller), 1 ether);
        controller.execute(payee, 1 ether, "", 0, 0);
        assertEq(payee.balance, 1 ether);
        ProtocolTimelock.CheckedCall memory action;
        action.target = payee;
        action.runtimeHash = payee.codehash;
        action.data = abi.encodeCall(this.reportFalse, ());
        action.beforeChecks = ProtocolCustody.check(address(this), action.data, keccak256(abi.encode(false)));
        action.afterChecks = action.beforeChecks;
        bytes memory data = abi.encodeCall(controller.callChecked, (action));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(abi.encodeWithSelector(RemoteCommand.RuntimeHashMismatch.selector, payee));
        controller.execute(address(controller), 0, data, 0, 0);
    }

    function testCheckedReadAndWriteUseTheSameResultLimit() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        // ABI bytes return data has a 64-byte head. The first call is exactly 16 KiB.
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(this);
        action.runtimeHash = address(this).codehash;
        action.data = abi.encodeCall(this.response, (16_320));
        action.returnHash = keccak256(abi.encode(new bytes(16_320)));
        action.beforeChecks = ProtocolCustody.check(address(this), action.data, action.returnHash);
        action.afterChecks = action.beforeChecks;
        bytes memory data = abi.encodeCall(controller.callChecked, (action));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        controller.execute(address(controller), 0, data, 0, 0);

        action.data = abi.encodeCall(this.response, (16_321));
        data = abi.encodeCall(controller.callChecked, (action));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(RemoteCommand.ResponseTooLarge.selector);
        controller.execute(address(controller), 0, data, 0, 0);

        action.beforeChecks[0].data = action.data;
        data = abi.encodeCall(controller.callChecked, (action));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(RemoteCommand.ResponseTooLarge.selector);
        controller.execute(address(controller), 0, data, 0, 0);
    }

    function response(uint256 length) external pure returns (bytes memory) {
        return new bytes(length);
    }

    function testLateOperationRequiresFreshSchedule() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        HandoffTarget target = new HandoffTarget();
        bytes memory data = ProtocolCustody.ownershipAcceptance(target, address(controller));
        controller.schedule(address(controller), 0, data, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.expectRevert(ProtocolTimelock.ExpiredOperation.selector);
        controller.execute(address(controller), 0, data, 0, 0);
    }
}
