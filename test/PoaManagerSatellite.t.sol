// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {RemoteCommand} from "../src/crosschain/RemoteCommand.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {ImplementationRegistry} from "../src/ImplementationRegistry.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PoaManagerSatellite} from "../src/crosschain/PoaManagerSatellite.sol";

/*──────────── Dummy implementations for testing ───────────*/
contract SatDummyImplV1 {
    function version() external pure returns (string memory) {
        return "v1";
    }
}

contract SatDummyImplV2 {
    function version() external pure returns (string memory) {
        return "v2";
    }
}

contract PoaManagerSatelliteTest is Test {
    ImplementationRegistry reg;
    PoaManager pm;
    PoaManagerSatellite satellite;

    SatDummyImplV1 implV1;
    SatDummyImplV2 implV2;

    address mailbox = address(0xAA11);
    uint32 hubDomain = 1;
    address hubAddr = address(0x4455);
    address nonOwner = address(0xBEEF);

    function setUp() public {
        // Deploy ImplementationRegistry behind a beacon proxy
        ImplementationRegistry regImpl = new ImplementationRegistry();
        UpgradeableBeacon regBeacon = new UpgradeableBeacon(address(regImpl), address(this));
        reg = ImplementationRegistry(address(new BeaconProxy(address(regBeacon), "")));
        reg.initialize(address(this));

        // Deploy PoaManager with registry
        pm = new PoaManager(address(reg));
        reg.transferOwnership(address(pm));

        vm.mockCall(mailbox, abi.encodeWithSignature("localDomain()"), abi.encode(uint32(2)));

        // Deploy Satellite
        satellite = new PoaManagerSatellite(address(pm), mailbox, hubDomain, hubAddr);

        // Transfer PM ownership to satellite
        pm.transferOwnership(address(satellite));

        // Deploy dummy impls
        implV1 = new SatDummyImplV1();
        implV2 = new SatDummyImplV2();
    }

    /*──────────── Helpers ───────────*/

    function _wrap(RemoteCommand.Action memory action) internal view returns (bytes memory) {
        action.runtimeHash = action.target.codehash;
        RemoteCommand.Envelope memory env = RemoteCommand.Envelope({
            destination: 2,
            recipient: address(satellite),
            sequence: satellite.appliedSequence(RemoteCommand.stream(action)) + 1,
            validUntil: uint64(block.timestamp + 7 days),
            action: action
        });
        return abi.encode(RemoteCommand.VERSION, env);
    }

    function _upgradePayload(string memory typeName, address impl, string memory ver)
        internal
        view
        returns (bytes memory)
    {
        RemoteCommand.Action memory action;
        action.kind = 1;
        action.typeName = typeName;
        action.target = impl;
        action.version = ver;
        bytes32 typeId = keccak256(bytes(typeName));
        if (address(pm.beacons(typeId)) != address(0)) {
            action.previousImplementation = pm.getCurrentImplementationById(typeId);
        }
        return _wrap(action);
    }

    function _addTypePayload(string memory typeName, address impl) internal view returns (bytes memory) {
        RemoteCommand.Action memory action;
        action.kind = 2;
        action.typeName = typeName;
        action.target = impl;
        return _wrap(action);
    }

    function testReviewedReleaseChecksIdentityAndSequence() public {
        bytes memory body = _addTypePayload("Verified", address(implV1));
        (, RemoteCommand.Envelope memory env) = abi.decode(body, (uint8, RemoteCommand.Envelope));
        env.action.runtimeHash = bytes32(uint256(1));
        vm.expectRevert(abi.encodeWithSelector(PoaManagerSatellite.RuntimeHashMismatch.selector, address(implV1)));
        _deliverMessage(abi.encode(RemoteCommand.VERSION, env));
        _deliverMessage(body);
        vm.expectRevert(PoaManagerSatellite.StaleCommand.selector);
        _deliverMessage(body);
    }

    function testOrderedCommandsResumeAfterExplicitExpirySkip() public {
        bytes memory body = _addTypePayload("Ordered", address(implV1));
        (, RemoteCommand.Envelope memory env) = abi.decode(body, (uint8, RemoteCommand.Envelope));
        uint64 deadline = env.validUntil;
        env.sequence = 2;
        env.validUntil = deadline + 7 days;
        bytes memory successor = abi.encode(RemoteCommand.VERSION, env);
        vm.expectRevert(PoaManagerSatellite.StaleCommand.selector);
        _deliverMessage(successor);
        env.sequence = 1;
        env.validUntil = deadline;
        bytes memory skip = abi.encode(RemoteCommand.SKIP_EXPIRED, env);
        vm.expectRevert(PoaManagerSatellite.ExpiredCommand.selector);
        _deliverMessage(skip);
        vm.warp(uint256(deadline) + 1);
        _deliverMessage(skip);
        _deliverMessage(successor);
        assertEq(pm.getCurrentImplementationById(keccak256("Ordered")), address(implV1));
    }

    function _deliverMessage(bytes memory body) internal {
        vm.prank(mailbox);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  1. handle upgrades local beacon
    // ══════════════════════════════════════════════════════════

    function testHandleUpgradesLocalBeacon() public {
        satellite.addContractType("Widget", address(implV1));

        _deliverMessage(_upgradePayload("Widget", address(implV2), "v2"));

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  2. handle adds contract type
    // ══════════════════════════════════════════════════════════

    function testHandleAddsContractType() public {
        _deliverMessage(_addTypePayload("Gadget", address(implV1)));

        bytes32 typeId = keccak256(bytes("Gadget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  3. Rejects non-mailbox caller
    // ══════════════════════════════════════════════════════════

    function testRejectsNonMailboxCaller() public {
        bytes memory body = _addTypePayload("Widget", address(implV1));

        vm.prank(address(0xDEAD));
        vm.expectRevert(PoaManagerSatellite.UnauthorizedMailbox.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  4. Rejects wrong origin domain
    // ══════════════════════════════════════════════════════════

    function testRejectsWrongOriginDomain() public {
        bytes memory body = _addTypePayload("Widget", address(implV1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.UnauthorizedOrigin.selector);
        satellite.handle(999, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  5. Rejects wrong sender address
    // ══════════════════════════════════════════════════════════

    function testRejectsWrongSenderAddress() public {
        bytes memory body = _addTypePayload("Widget", address(implV1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.UnauthorizedSender.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(address(0xBAD)))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  6. Rejects unknown message type
    // ══════════════════════════════════════════════════════════

    function testRejectsUnknownMessageType() public {
        bytes memory body = abi.encode(uint8(0xFF), "Widget", address(implV1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.UnknownMessageType.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  7. upgradeBeaconDirect by owner (emergency)
    // ══════════════════════════════════════════════════════════

    function testUpgradeBeaconDirectByOwner() public {
        satellite.addContractType("Widget", address(implV1));

        satellite.upgradeBeaconDirect("Widget", address(implV2), "v2");

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  8. Non-owner cannot upgradeBeaconDirect
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotUpgradeBeaconDirect() public {
        satellite.addContractType("Widget", address(implV1));

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.upgradeBeaconDirect("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  9. handle reverts if impl has no code
    // ══════════════════════════════════════════════════════════

    function testHandleRevertsIfImplNotDeployed() public {
        address noCode = address(0xDEADC0DE);
        bytes memory body = _addTypePayload("Ghost", noCode);

        vm.prank(mailbox);
        vm.expectRevert(abi.encodeWithSelector(PoaManagerSatellite.RuntimeHashMismatch.selector, noCode));
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  10. Non-owner cannot addContractType
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotAddContractType() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.addContractType("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  11. Non-owner cannot updateImplRegistry
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotUpdateImplRegistry() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.updateImplRegistry(address(0x1234));
    }

    // ══════════════════════════════════════════════════════════
    //  12. updateImplRegistry passthrough works
    // ══════════════════════════════════════════════════════════

    function testUpdateImplRegistryPassthrough() public {
        ImplementationRegistry newRegImpl = new ImplementationRegistry();
        UpgradeableBeacon newRegBeacon = new UpgradeableBeacon(address(newRegImpl), address(this));
        ImplementationRegistry newReg = ImplementationRegistry(address(new BeaconProxy(address(newRegBeacon), "")));
        newReg.initialize(address(this));
        newReg.transferOwnership(address(pm));

        satellite.updateImplRegistry(address(newReg));
        assertEq(address(pm.registry()), address(newReg), "Registry should be updated via satellite");
    }

    // ══════════════════════════════════════════════════════════
    //  13. handle upgrade emits UpgradeReceived event
    // ══════════════════════════════════════════════════════════

    function testHandleUpgradeEmitsEvent() public {
        satellite.addContractType("Widget", address(implV1));

        bytes32 typeId = keccak256(bytes("Widget"));

        vm.expectEmit(true, false, false, true);
        emit PoaManagerSatellite.UpgradeReceived(typeId, address(implV2), "v2", hubDomain);
        _deliverMessage(_upgradePayload("Widget", address(implV2), "v2"));
    }

    // ══════════════════════════════════════════════════════════
    //  14. handle addContractType emits ContractTypeReceived event
    // ══════════════════════════════════════════════════════════

    function testHandleAddTypeEmitsEvent() public {
        bytes32 typeId = keccak256(bytes("Gadget"));

        vm.expectEmit(true, false, false, true);
        emit PoaManagerSatellite.ContractTypeReceived(typeId, "Gadget", address(implV1), hubDomain);
        _deliverMessage(_addTypePayload("Gadget", address(implV1)));
    }

    // ══════════════════════════════════════════════════════════
    //  15. handle upgrade reverts for unknown type
    // ══════════════════════════════════════════════════════════

    function testHandleUpgradeRevertsForUnknownType() public {
        // Attempt to upgrade a type that was never registered
        bytes memory body = _upgradePayload("NonExistent", address(implV2), "v2");

        vm.prank(mailbox);
        vm.expectRevert(PoaManager.TypeUnknown.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  16. Sequential upgrades via handle
    // ══════════════════════════════════════════════════════════

    function testSequentialUpgradesViaHandle() public {
        SatDummyImplV1 implV1b = new SatDummyImplV1(); // different address, same code
        satellite.addContractType("Widget", address(implV1));

        _deliverMessage(_upgradePayload("Widget", address(implV2), "v2"));
        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2), "Should be V2");

        // Upgrade again to implV1b (different address)
        _deliverMessage(_upgradePayload("Widget", address(implV1b), "v3"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV1b), "Should be V1b");
    }

    // ══════════════════════════════════════════════════════════
    //  17. handle upgrade with same impl reverts (SameImplementation)
    // ══════════════════════════════════════════════════════════

    function testHandleUpgradeWithSameImplReverts() public {
        satellite.addContractType("Widget", address(implV1));

        bytes memory body = _upgradePayload("Widget", address(implV1), "v2");

        vm.prank(mailbox);
        vm.expectRevert(PoaManager.SameImplementation.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  18. Constructor reverts on zero poaManager
    // ══════════════════════════════════════════════════════════

    function testConstructorRevertsZeroPoaManager() public {
        vm.expectRevert(PoaManagerSatellite.ZeroAddress.selector);
        new PoaManagerSatellite(address(0), mailbox, hubDomain, hubAddr);
    }

    // ══════════════════════════════════════════════════════════
    //  19. Constructor reverts on zero mailbox
    // ══════════════════════════════════════════════════════════

    function testConstructorRevertsZeroMailbox() public {
        vm.expectRevert(PoaManagerSatellite.ZeroAddress.selector);
        new PoaManagerSatellite(address(pm), address(0), hubDomain, hubAddr);
    }

    // ══════════════════════════════════════════════════════════
    //  20. Constructor reverts on zero hubAddress
    // ══════════════════════════════════════════════════════════

    function testConstructorRevertsZeroHubAddress() public {
        vm.expectRevert(PoaManagerSatellite.ZeroAddress.selector);
        new PoaManagerSatellite(address(pm), mailbox, hubDomain, address(0));
    }

    // ══════════════════════════════════════════════════════════
    //  21. Paused satellite blocks handle
    // ══════════════════════════════════════════════════════════

    function testPausedSatelliteBlocksHandle() public {
        satellite.addContractType("Widget", address(implV1));
        satellite.setPaused(true);

        bytes memory body = _upgradePayload("Widget", address(implV2), "v2");

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.IsPaused.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  22. Paused satellite allows direct upgrade
    // ══════════════════════════════════════════════════════════

    function testPausedSatelliteAllowsDirectUpgrade() public {
        satellite.addContractType("Widget", address(implV1));
        satellite.setPaused(true);

        satellite.upgradeBeaconDirect("Widget", address(implV2), "v2");

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  23. Pause/unpause toggle works
    // ══════════════════════════════════════════════════════════

    function testPauseUnpauseToggle() public {
        satellite.addContractType("Widget", address(implV1));

        satellite.setPaused(true);
        assertTrue(satellite.paused());

        // handle blocked
        bytes memory body = _upgradePayload("Widget", address(implV2), "v2");
        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.IsPaused.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);

        // unpause
        satellite.setPaused(false);
        assertFalse(satellite.paused());

        // handle succeeds
        _deliverMessage(body);
        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  24. Non-owner cannot setPaused
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotSetPaused() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.setPaused(true);
    }

    // ══════════════════════════════════════════════════════════
    //  25. transferPoaManagerOwnership works
    // ══════════════════════════════════════════════════════════

    function testTransferPoaManagerOwnership() public {
        address newOwner = address(0xCAFE);

        satellite.transferPoaManagerOwnership(newOwner);

        assertEq(pm.owner(), newOwner, "PM ownership should transfer");
    }

    // ══════════════════════════════════════════════════════════
    //  26. Non-owner cannot transferPoaManagerOwnership
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotTransferPoaManagerOwnership() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.transferPoaManagerOwnership(address(0xCAFE));
    }

    // ══════════════════════════════════════════════════════════
    //  27. transferPoaManagerOwnership reverts on zero address
    // ══════════════════════════════════════════════════════════

    function testTransferPoaManagerOwnershipRevertsZeroAddress() public {
        vm.expectRevert(PoaManagerSatellite.ZeroAddress.selector);
        satellite.transferPoaManagerOwnership(address(0));
    }

    // ══════════════════════════════════════════════════════════
    //  28. handle with malformed payload reverts
    // ══════════════════════════════════════════════════════════

    function testHandleMalformedPayloadReverts() public {
        // Send a truncated payload (< 32 bytes)
        bytes memory truncated = hex"0102";

        vm.prank(mailbox);
        vm.expectRevert();
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), truncated);
    }

    // ══════════════════════════════════════════════════════════
    //  29. Pause emits PauseSet event
    // ══════════════════════════════════════════════════════════

    function testPauseEmitsEvent() public {
        vm.expectEmit(false, false, false, true);
        emit PoaManagerSatellite.PauseSet(true);
        satellite.setPaused(true);
    }

    // ══════════════════════════════════════════════════════════
    //  30. renounceOwnership reverts
    // ══════════════════════════════════════════════════════════

    function testRenounceOwnershipReverts() public {
        vm.expectRevert(PoaManagerSatellite.CannotRenounce.selector);
        satellite.renounceOwnership();
    }

    // ══════════════════════════════════════════════════════════
    //  31. Paused satellite still rejects unauthorized callers first
    // ══════════════════════════════════════════════════════════

    function testPausedSatelliteRejectsUnauthorizedFirst() public {
        satellite.setPaused(true);

        // An unauthorized caller should get UnauthorizedMailbox, NOT IsPaused
        vm.prank(address(0xDEAD));
        vm.expectRevert(PoaManagerSatellite.UnauthorizedMailbox.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), hex"00");
    }

    // ══════════════════════════════════════════════════════════
    //  32. Admin Call Passthrough
    // ══════════════════════════════════════════════════════════

    function testSatelliteAdminCallPassthrough() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        satellite.adminCall(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 77));
        assertEq(target.value(), 77);
    }

    function testSatelliteAdminCallOnlyOwner() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        satellite.adminCall(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 77));
    }

    /*──────────── Admin Call Cross-Chain Helper ───────────*/

    function _adminCallPayload(address target, bytes memory data) internal view returns (bytes memory) {
        RemoteCommand.Action memory action;
        action.kind = 3;
        action.target = target;
        action.data = data;
        action.returnHash = keccak256("");
        action.beforeChecks = new RemoteCommand.StateCheck[](1);
        action.afterChecks = new RemoteCommand.StateCheck[](1);
        action.beforeChecks[0] = RemoteCommand.StateCheck(
            address(pm), abi.encodeWithSignature("owner()"), keccak256(abi.encode(address(satellite)))
        );
        action.afterChecks[0] = action.beforeChecks[0];
        return _wrap(action);
    }

    // ══════════════════════════════════════════════════════════
    //  33. handle admin call executes on target
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallExecutesOnTarget() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));

        _deliverMessage(_adminCallPayload(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 42)));

        assertEq(target.value(), 42, "Target value should be set via admin call");
    }

    // ══════════════════════════════════════════════════════════
    //  34. handle admin call emits event
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallEmitsEvent() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        bytes memory data = abi.encodeWithSignature("setValueOnlyPM(uint256)", 42);

        vm.expectEmit(true, false, false, true);
        emit PoaManagerSatellite.AdminCallReceived(address(target), data, hubDomain);
        _deliverMessage(_adminCallPayload(address(target), data));
    }

    // ══════════════════════════════════════════════════════════
    //  35. handle admin call rejects non-mailbox
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallRejectsNonMailbox() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        bytes memory body = _adminCallPayload(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));

        vm.prank(address(0xDEAD));
        vm.expectRevert(PoaManagerSatellite.UnauthorizedMailbox.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  36. handle admin call rejects wrong origin
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallRejectsWrongOrigin() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        bytes memory body = _adminCallPayload(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.UnauthorizedOrigin.selector);
        satellite.handle(999, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  37. handle admin call rejects wrong sender
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallRejectsWrongSender() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        bytes memory body = _adminCallPayload(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.UnauthorizedSender.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(address(0xBAD)))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  38. handle admin call paused reverts
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallPausedReverts() public {
        MockAdminTargetSat target = new MockAdminTargetSat(address(pm));
        satellite.setPaused(true);

        bytes memory body = _adminCallPayload(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));

        vm.prank(mailbox);
        vm.expectRevert(PoaManagerSatellite.IsPaused.selector);
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }

    // ══════════════════════════════════════════════════════════
    //  39. handle admin call reverts when target reverts
    // ══════════════════════════════════════════════════════════

    function testHandleAdminCallRevertsWhenTargetReverts() public {
        SatRevertingTarget revertTarget = new SatRevertingTarget();

        bytes memory body = _adminCallPayload(address(revertTarget), abi.encodeWithSignature("doRevert()"));

        vm.prank(mailbox);
        vm.expectRevert("always reverts");
        satellite.handle(hubDomain, bytes32(uint256(uint160(hubAddr))), body);
    }
}

/// @dev Mock target that gates a function behind msg.sender == poaManager
contract MockAdminTargetSat {
    address public poaManager;
    uint256 public value;

    constructor(address _pm) {
        poaManager = _pm;
    }

    function setValueOnlyPM(uint256 _val) external {
        require(msg.sender == poaManager, "not pm");
        value = _val;
    }
}

/// @dev Mock target that always reverts (for satellite tests)
contract SatRevertingTarget {
    function doRevert() external pure {
        revert("always reverts");
    }
}
