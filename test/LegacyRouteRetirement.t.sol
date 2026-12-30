// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {
    ILegacyRouteMailbox,
    PrepareProtocolRouteWithThreeRetirements
} from "../script/upgrades/UpgradeProtocolRoute.s.sol";

contract LegacyRouteRetirementTest is Test {
    RetirementGateHarness private gate;
    bytes32 private constant FOURTH = keccak256("another historical dispatch");

    function setUp() public {
        gate = new RetirementGateHarness();
    }

    function testAcceptsOnlyTheReviewedPendingSetRegardlessOfOrder() external {
        bytes32[] memory ids = gate.reviewedIds();
        (ids[0], ids[2]) = (ids[2], ids[0]);
        gate.checkSet(ids);
        ids[0] = ids[1];
        vm.expectRevert("wrong retirement set");
        gate.checkSet(ids);
        ids[0] = FOURTH;
        vm.expectRevert("wrong retirement set");
        gate.checkSet(ids);
    }

    function testEveryOtherDispatchNeedsDeliveryAndEveryRetiredIdMustBePresent() external {
        bytes32[] memory pending = gate.reviewedIds();
        bytes32[] memory all = new bytes32[](4);
        for (uint256 i; i < pending.length; ++i) {
            all[i] = pending[i];
        }
        all[3] = FOURTH;
        vm.expectRevert("unexpected legacy delivery status");
        gate.checkDeliveries(all, pending);
        gate.markDelivered(FOURTH);
        gate.checkDeliveries(all, pending);
        vm.expectRevert("unexpected legacy delivery status");
        gate.checkDeliveries(all, new bytes32[](0));

        bytes32[] memory missing = new bytes32[](2);
        missing[0] = pending[0];
        missing[1] = pending[2];
        vm.expectRevert("retired command missing from inventory");
        gate.checkDeliveries(missing, pending);

        all[3] = pending[2];
        vm.expectRevert("duplicate delivery");
        gate.checkDeliveries(all, pending);
        gate.markDelivered(pending[0]);
        vm.expectRevert("unexpected legacy delivery status");
        gate.checkDeliveries(pending, pending);
    }

    function testOmittedOrSubstitutedLaterDispatchBlocksRetirement() external {
        bytes memory message = hex"03040302";
        bytes32[] memory reported = new bytes32[](1);
        reported[0] = keccak256(message);
        gate.checkSourceDispatch(reported, 0, abi.encode(message));
        vm.expectRevert("unreported source dispatch");
        gate.checkSourceDispatch(reported, 1, abi.encode(message));
        vm.expectRevert("unreported source dispatch");
        gate.checkSourceDispatch(reported, 0, abi.encode(bytes(hex"03040303")));
    }

    function testDigestIsCheckedBeforePreparation() external {
        string memory file = "script/config/governance-witnesses.json";
        vm.expectRevert("queue digest mismatch");
        gate.run(file, bytes32(0));
    }
}

contract RetirementGateHarness is PrepareProtocolRouteWithThreeRetirements, ILegacyRouteMailbox {
    mapping(bytes32 => bool) public delivered;

    function reviewedIds() external pure returns (bytes32[] memory ids) {
        Dispatch[3] memory commands = _messages();
        ids = new bytes32[](commands.length);
        for (uint256 i; i < commands.length; ++i) {
            ids[i] = commands[i].id;
        }
    }

    function checkSourceDispatch(bytes32[] memory reported, uint256 index, bytes memory data) external pure {
        _matchSourceDispatch(reported, index, data);
    }

    function checkSet(bytes32[] memory ids) external pure {
        _checkRetirementSet(ids);
    }

    function markDelivered(bytes32 id) external {
        delivered[id] = true;
    }

    function checkDeliveries(bytes32[] memory ids, bytes32[] memory retired) external view {
        _checkReportedDeliveries(this, ids, retired);
    }
}
