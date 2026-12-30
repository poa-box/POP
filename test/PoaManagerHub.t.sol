// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {PrepareReviewedRelease} from "../script/plumbing/CrossChainUpgrade.s.sol";
import {ReviewedRelease} from "../script/helpers/ReviewedRelease.sol";
import {ProtocolCustody} from "../script/helpers/ProtocolCustody.sol";
import {ProtocolTimelock} from "../src/ProtocolTimelock.sol";
import {ReviewedHubFixture} from "./mocks/ReviewedHubFixture.sol";
import {RemoteCommand} from "../src/crosschain/RemoteCommand.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {ImplementationRegistry} from "../src/ImplementationRegistry.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PoaManagerHub} from "../src/crosschain/PoaManagerHub.sol";
import {MockMailbox} from "./mocks/MockMailbox.sol";
import {IMessageRecipient} from "../src/crosschain/interfaces/IHyperlane.sol";

/*──────────── Dummy implementations for testing ───────────*/
contract HubDummyImplV1 {
    function version() external pure returns (string memory) {
        return "v1";
    }
}

contract HubDummyImplV2 {
    function version() external pure returns (string memory) {
        return "v2";
    }
}

/// @dev No-op Hyperlane recipient so MockMailbox's synchronous delivery doesn't revert.
contract NoopRecipient is IMessageRecipient {
    function handle(uint32, bytes32, bytes calldata) external override {}
}

contract PoaManagerHubTest is Test {
    ImplementationRegistry reg;
    PoaManager pm;
    MockMailbox mailbox;
    ReviewedHubFixture hub;
    NoopRecipient noopSatellite;

    HubDummyImplV1 implV1;
    HubDummyImplV2 implV2;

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

        // Deploy MockMailbox on domain 1
        mailbox = new MockMailbox(1);

        // Deploy Hub
        hub = new ReviewedHubFixture(address(pm), address(mailbox));

        // Transfer PM ownership to hub
        pm.transferOwnership(address(hub));

        // Deploy dummy impls
        implV1 = new HubDummyImplV1();
        implV2 = new HubDummyImplV2();

        // Deploy a no-op satellite recipient for cross-chain tests
        noopSatellite = new NoopRecipient();
    }

    // ══════════════════════════════════════════════════════════
    //  1. upgradeBeaconCrossChain upgrades local AND dispatches
    // ══════════════════════════════════════════════════════════

    function testTimelockedReleaseCompletesFromPublicExecutor() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.addContractType("Widget", address(implV1));
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        hub.transferOwnership(address(controller));
        bytes memory accept = ProtocolCustody.ownershipAcceptance(hub, address(controller));
        controller.schedule(address(controller), 0, accept, 0, 0, 2 days);
        vm.warp(block.timestamp + 2 days);
        controller.execute(address(controller), 0, accept, 0, 0);

        RemoteCommand.Action memory change;
        change.kind = 1;
        change.typeName = "Widget";
        change.target = address(implV2);
        change.previousImplementation = address(implV1);
        change.version = "v2";
        RemoteCommand.Release memory release = hub.fixtureRelease(change, 0);
        bytes memory checked = ReviewedRelease.wrapped(hub, abi.encodeCall(hub.executeReviewed, (release)));
        controller.schedule(address(controller), 0, checked, 0, 0, 2 days);
        vm.warp(block.timestamp + 2 days);
        vm.prank(makeAddr("relayer"));
        controller.execute(address(controller), 0, checked, 0, 0);
        assertEq(pm.getCurrentImplementationById(keccak256("Widget")), address(implV2));
        assertEq(mailbox.dispatchedCount(), 1);
    }

    function testLegacySubmissionExecutesPreparedMultiDestinationFees() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.registerSatellite(43, address(noopSatellite));
        hub.addContractType("Widget", address(implV1));
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        hub.transferOwnership(address(controller));
        bytes memory accept = ProtocolCustody.ownershipAcceptance(hub, address(controller));
        controller.schedule(address(controller), 0, accept, 0, 0, 2 days);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        controller.execute(address(controller), 0, accept, 0, 0);

        RemoteCommand.Action memory change;
        change.kind = 1;
        change.typeName = "Widget";
        change.target = address(implV2);
        change.previousImplementation = address(implV1);
        change.version = "v2";
        RemoteCommand.Release memory release = hub.fixtureRelease(change, 0);
        release.destinations[0].fee = 0.002 ether;
        release.destinations[1].fee = 0.007 ether;
        string memory encoded = vm.toString(abi.encode(release));
        vm.setEnv("REVIEWED_RELEASE", encoded);
        vm.setEnv("RELEASE_SALT", vm.toString(keccak256("reviewed release")));
        bytes32 manifestKey =
            keccak256(abi.encode(block.chainid, address(hub), uint8(1), "Widget", address(implV2), "v2", bytes("")));
        vm.setEnv(string.concat("REVIEWED_RELEASE_", vm.toString(manifestKey)), encoded);

        PrepareReviewedRelease builder = new PrepareReviewedRelease();
        vm.setEnv("EXPECTED_GOVERNANCE_EXECUTION_AT", vm.toString(vm.getBlockTimestamp() - 1));
        vm.expectRevert("Release deadline too early");
        builder.run();
        vm.setEnv("EXPECTED_GOVERNANCE_EXECUTION_AT", vm.toString(vm.getBlockTimestamp()));
        (address timelock, bytes memory schedule,, uint256 value) = builder.run();
        assertEq(timelock, address(controller));
        assertEq(value, 0.009 ether);
        (bool ok,) = timelock.call(schedule);
        assertTrue(ok);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectCall(address(mailbox), 0.002 ether, abi.encodeWithSelector(MockMailbox.dispatch.selector, uint32(42)));
        vm.expectCall(address(mailbox), 0.007 ether, abi.encodeWithSelector(MockMailbox.dispatch.selector, uint32(43)));
        ReviewedRelease.upgrade(hub, "Widget", address(implV2), "v2");
        assertEq(address(mailbox).balance, value);
        assertEq(mailbox.dispatchedCount(), 2);
        assertEq(pm.getCurrentImplementationById(keccak256("Widget")), address(implV2));
    }

    function testSchedulingChecksBridgeDeliveryWindow() public {
        ProtocolTimelock controller = new ProtocolTimelock(address(this), makeAddr("guardian"), 2 days);
        RemoteCommand.Release memory release;
        release.validUntil = uint64(block.timestamp + 2 days);
        bytes memory checked = ReviewedRelease.wrapped(hub, abi.encodeCall(hub.executeReviewed, (release)));
        vm.expectRevert(ProtocolTimelock.ExpiredOperation.selector);
        controller.schedule(address(controller), 0, checked, 0, 0, 2 days);
    }

    function testUncommittedLegacyDispatchIsDisabled() public {
        vm.expectRevert(PoaManagerHub.ReviewedReleaseRequired.selector);
        hub.upgradeBeaconCrossChain("Widget", address(implV2), "v2");
        vm.expectRevert(PoaManagerHub.ReviewedReleaseRequired.selector);
        hub.addContractTypeCrossChain("Widget", address(implV2));
        vm.expectRevert(PoaManagerHub.ReviewedReleaseRequired.selector);
        hub.adminCallCrossChain(address(pm), "");
    }

    function testUpgradeBeaconCrossChainUpgradesLocalAndDispatches() public {
        hub.addContractType("Widget", address(implV1));
        hub.registerSatellite(42, address(noopSatellite));

        hub.fixtureUpgrade("Widget", address(implV2), "v2");

        // Local beacon upgraded
        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));

        // Mailbox received 1 dispatch
        assertEq(mailbox.dispatchedCount(), 1);

        // Verify payload
        (uint32 destDomain, bytes32 recipient, bytes memory body) = mailbox.dispatched(0);
        assertEq(destDomain, 42);
        assertEq(recipient, bytes32(uint256(uint160(address(noopSatellite)))));

        (uint8 format, RemoteCommand.Envelope memory env) = abi.decode(body, (uint8, RemoteCommand.Envelope));
        assertEq(format, RemoteCommand.VERSION);
        assertEq(env.action.kind, 1);
        assertEq(env.action.typeName, "Widget");
        assertEq(env.action.target, address(implV2));
        assertEq(env.action.runtimeHash, address(implV2).codehash);
        assertEq(env.action.previousImplementation, address(implV1));
        assertEq(env.action.version, "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  2. upgradeBeaconLocal — no dispatch
    // ══════════════════════════════════════════════════════════

    function testUpgradeBeaconLocalNoDispatch() public {
        hub.addContractType("Widget", address(implV1));
        hub.registerSatellite(42, address(noopSatellite));

        hub.upgradeBeaconLocal("Widget", address(implV2), "v2");

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
        assertEq(mailbox.dispatchedCount(), 0);
    }

    // ══════════════════════════════════════════════════════════
    //  3. registerSatellite / removeSatellite
    // ══════════════════════════════════════════════════════════

    function testRegisterAndRemoveSatellite() public {
        hub.registerSatellite(10, address(0xAAAA));
        hub.registerSatellite(20, address(0xBBBB));
        assertEq(hub.satelliteCount(), 2);

        (uint32 d1, bytes32 s1, bool a1) = hub.satellites(0);
        assertEq(d1, 10);
        assertEq(s1, bytes32(uint256(uint160(address(0xAAAA)))));
        assertTrue(a1);

        hub.removeSatellite(0);
        (,, bool a1After) = hub.satellites(0);
        assertFalse(a1After);

        (,, bool a2) = hub.satellites(1);
        assertTrue(a2);
    }

    // ══════════════════════════════════════════════════════════
    //  4. Paused hub blocks cross-chain upgrades
    // ══════════════════════════════════════════════════════════

    function testPausedHubBlocksCrossChain() public {
        hub.addContractType("Widget", address(implV1));
        hub.registerSatellite(42, address(noopSatellite));
        hub.setPaused(true);

        vm.expectRevert(PoaManagerHub.IsPaused.selector);
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  5. Paused hub allows local upgrade
    // ══════════════════════════════════════════════════════════

    function testPausedHubAllowsLocalUpgrade() public {
        hub.addContractType("Widget", address(implV1));
        hub.setPaused(true);

        hub.upgradeBeaconLocal("Widget", address(implV2), "v2");

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  6. Only owner can upgrade
    // ══════════════════════════════════════════════════════════

    function testOnlyOwnerCanUpgrade() public {
        hub.addContractType("Widget", address(implV1));

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.fixtureUpgrade("Widget", address(implV2), "v2");

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.upgradeBeaconLocal("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  7. Only owner can register satellite
    // ══════════════════════════════════════════════════════════

    function testOnlyOwnerCanRegisterSatellite() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.registerSatellite(42, address(0x1234));
    }

    // ══════════════════════════════════════════════════════════
    //  8. addContractType (local only)
    // ══════════════════════════════════════════════════════════

    function testAddContractType() public {
        hub.addContractType("Widget", address(implV1));

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  9. addContractTypeCrossChain dispatches to active satellites
    // ══════════════════════════════════════════════════════════

    function testAddContractTypeCrossChain() public {
        NoopRecipient noopSatellite2 = new NoopRecipient();
        hub.registerSatellite(42, address(noopSatellite));
        hub.registerSatellite(99, address(noopSatellite2));
        hub.removeSatellite(1); // deactivate domain 99

        hub.fixtureAdd("Widget", address(implV1));

        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV1));

        // Only 1 dispatch (inactive satellite skipped)
        assertEq(mailbox.dispatchedCount(), 1);

        (uint32 destDomain,, bytes memory body) = mailbox.dispatched(0);
        assertEq(destDomain, 42);

        (, RemoteCommand.Envelope memory env) = abi.decode(body, (uint8, RemoteCommand.Envelope));
        assertEq(env.action.kind, 2);
        assertEq(env.action.typeName, "Widget");
        assertEq(env.action.target, address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  10. Constructor reverts on zero poaManager address
    // ══════════════════════════════════════════════════════════

    function testConstructorRevertsZeroPoaManager() public {
        vm.expectRevert(PoaManagerHub.ZeroAddress.selector);
        new PoaManagerHub(address(0), address(mailbox));
    }

    // ══════════════════════════════════════════════════════════
    //  11. Constructor reverts on zero mailbox address
    // ══════════════════════════════════════════════════════════

    function testConstructorRevertsZeroMailbox() public {
        vm.expectRevert(PoaManagerHub.ZeroAddress.selector);
        new PoaManagerHub(address(pm), address(0));
    }

    // ══════════════════════════════════════════════════════════
    //  12. registerSatellite reverts on zero address
    // ══════════════════════════════════════════════════════════

    function testRegisterSatelliteRevertsZeroAddress() public {
        vm.expectRevert(PoaManagerHub.ZeroAddress.selector);
        hub.registerSatellite(42, address(0));
    }

    // ══════════════════════════════════════════════════════════
    //  13. Non-owner cannot removeSatellite
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotRemoveSatellite() public {
        hub.registerSatellite(42, address(noopSatellite));

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.removeSatellite(0);
    }

    // ══════════════════════════════════════════════════════════
    //  14. Non-owner cannot setPaused
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotSetPaused() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.setPaused(true);
    }

    // ══════════════════════════════════════════════════════════
    //  15. Non-owner cannot addContractType
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotAddContractType() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.addContractType("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  16. Non-owner cannot addContractTypeCrossChain
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotAddContractTypeCrossChain() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.fixtureAdd("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  17. Non-owner cannot updateImplRegistry
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotUpdateImplRegistry() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.updateImplRegistry(address(0x1234));
    }

    // ══════════════════════════════════════════════════════════
    //  18. Paused hub blocks addContractTypeCrossChain
    // ══════════════════════════════════════════════════════════

    function testPausedHubBlocksAddContractTypeCrossChain() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.setPaused(true);

        vm.expectRevert(PoaManagerHub.IsPaused.selector);
        hub.fixtureAdd("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  19. Multiple active satellites all receive dispatch
    // ══════════════════════════════════════════════════════════

    function testMultipleActiveSatellitesAllReceiveDispatch() public {
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));

        hub.addContractType("Widget", address(implV1));
        hub.fixtureUpgrade("Widget", address(implV2), "v2");

        assertEq(mailbox.dispatchedCount(), 3, "All 3 active satellites should receive dispatch");

        (uint32 d0,,) = mailbox.dispatched(0);
        (uint32 d1,,) = mailbox.dispatched(1);
        (uint32 d2,,) = mailbox.dispatched(2);
        assertEq(d0, 10);
        assertEq(d1, 20);
        assertEq(d2, 30);
    }

    // ══════════════════════════════════════════════════════════
    //  20. Upgrade with no satellites registered reverts
    // ══════════════════════════════════════════════════════════

    function testUpgradeWithNoSatellitesReverts() public {
        hub.addContractType("Widget", address(implV1));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  21. updateImplRegistry passthrough works
    // ══════════════════════════════════════════════════════════

    function testUpdateImplRegistryPassthrough() public {
        // Deploy a new registry
        ImplementationRegistry newRegImpl = new ImplementationRegistry();
        UpgradeableBeacon newRegBeacon = new UpgradeableBeacon(address(newRegImpl), address(this));
        ImplementationRegistry newReg = ImplementationRegistry(address(new BeaconProxy(address(newRegBeacon), "")));
        newReg.initialize(address(this));
        newReg.transferOwnership(address(pm));

        hub.updateImplRegistry(address(newReg));
        assertEq(address(pm.registry()), address(newReg), "Registry should be updated via hub");
    }

    // ══════════════════════════════════════════════════════════
    //  22. Pause and unpause toggle works
    // ══════════════════════════════════════════════════════════

    function testPauseUnpauseToggle() public {
        hub.addContractType("Widget", address(implV1));
        hub.registerSatellite(42, address(noopSatellite));

        hub.setPaused(true);
        assertTrue(hub.paused());

        vm.expectRevert(PoaManagerHub.IsPaused.selector);
        hub.fixtureUpgrade("Widget", address(implV2), "v2");

        hub.setPaused(false);
        assertFalse(hub.paused());

        // Should work again after unpause
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
        bytes32 typeId = keccak256(bytes("Widget"));
        assertEq(pm.getCurrentImplementationById(typeId), address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  23. Events emitted on cross-chain upgrade
    // ══════════════════════════════════════════════════════════

    function testEmitsCrossChainUpgradeDispatchedEvent() public {
        hub.addContractType("Widget", address(implV1));
        hub.registerSatellite(42, address(noopSatellite));

        bytes32 typeId = keccak256(bytes("Widget"));

        vm.expectEmit(true, false, false, true);
        emit PoaManagerHub.CrossChainUpgradeDispatched(typeId, address(implV2), "v2");
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  24. Events emitted on satellite registration
    // ══════════════════════════════════════════════════════════

    function testEmitsSatelliteRegisteredEvent() public {
        vm.expectEmit(true, false, false, true);
        emit PoaManagerHub.SatelliteRegistered(42, address(noopSatellite));
        hub.registerSatellite(42, address(noopSatellite));
    }

    // ══════════════════════════════════════════════════════════
    //  25. Events emitted on satellite removal
    // ══════════════════════════════════════════════════════════

    function testEmitsSatelliteRemovedEvent() public {
        hub.registerSatellite(42, address(noopSatellite));

        vm.expectEmit(true, false, false, false);
        emit PoaManagerHub.SatelliteRemoved(42);
        hub.removeSatellite(0);
    }

    // ══════════════════════════════════════════════════════════
    //  26. Events emitted on pause set
    // ══════════════════════════════════════════════════════════

    function testEmitsPauseSetEvent() public {
        vm.expectEmit(false, false, false, true);
        emit PoaManagerHub.PauseSet(true);
        hub.setPaused(true);
    }

    // ══════════════════════════════════════════════════════════
    //  27. withdrawETH rescues stuck ETH
    // ══════════════════════════════════════════════════════════

    function testWithdrawETHRescuesStuckFunds() public {
        // Send ETH to hub via payable function (simulating accidental overpayment)
        vm.deal(address(hub), 1 ether);

        address payable recipient = payable(address(0xCAFE));
        uint256 before = recipient.balance;

        hub.withdrawETH(recipient);

        assertEq(recipient.balance - before, 1 ether, "Recipient should receive 1 ether");
        assertEq(address(hub).balance, 0, "Hub should have 0 balance");
    }

    // ══════════════════════════════════════════════════════════
    //  28. withdrawETH reverts on zero address
    // ══════════════════════════════════════════════════════════

    function testWithdrawETHRevertsZeroAddress() public {
        vm.deal(address(hub), 1 ether);

        vm.expectRevert(PoaManagerHub.ZeroAddress.selector);
        hub.withdrawETH(payable(address(0)));
    }

    // ══════════════════════════════════════════════════════════
    //  29. Non-owner cannot withdrawETH
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotWithdrawETH() public {
        vm.deal(address(hub), 1 ether);

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.withdrawETH(payable(nonOwner));
    }

    // ══════════════════════════════════════════════════════════
    //  30. withdrawETH with zero balance succeeds (no-op)
    // ══════════════════════════════════════════════════════════

    function testWithdrawETHWithZeroBalanceSucceeds() public {
        assertEq(address(hub).balance, 0);

        address payable recipient = payable(address(0xCAFE));
        hub.withdrawETH(recipient);

        assertEq(recipient.balance, 0, "No ETH to send");
    }

    // ══════════════════════════════════════════════════════════
    //  31. Duplicate satellite registration causes duplicate dispatches
    // ══════════════════════════════════════════════════════════

    function testDuplicateSatelliteReverts() public {
        hub.registerSatellite(42, address(noopSatellite));

        vm.expectRevert(abi.encodeWithSelector(PoaManagerHub.DuplicateDomain.selector, uint32(42)));
        hub.registerSatellite(42, address(noopSatellite));
    }

    function testReRegisterAfterRemoveAllowsSameDomain() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0); // deactivate

        // Re-registering same domain after removal should succeed
        NoopRecipient noop2 = new NoopRecipient();
        hub.registerSatellite(42, address(noop2));
        assertEq(hub.satelliteCount(), 2, "Should have 2 entries (1 inactive + 1 active)");

        hub.addContractType("Widget", address(implV1));
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
        assertEq(mailbox.dispatchedCount(), 1, "Only the active re-registered entry should dispatch");
    }

    // ══════════════════════════════════════════════════════════
    //  32. ETH remainder refunded after upgrade
    // ══════════════════════════════════════════════════════════

    function testEthRemainderRefundedAfterUpgrade() public {
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));
        hub.addContractType("Widget", address(implV1));

        uint256 balanceBefore = address(this).balance;
        hub.fixtureUpgrade{value: 10}("Widget", address(implV2), "v2");
        uint256 balanceAfter = address(this).balance;

        // 10 / 3 = 3 per satellite, 1 remainder refunded
        assertEq(balanceBefore - balanceAfter, 9, "Should spend 9 wei (3 per satellite), refund 1");
    }

    // ══════════════════════════════════════════════════════════
    //  33. ETH remainder refunded after addContractTypeCrossChain
    // ══════════════════════════════════════════════════════════

    function testEthRemainderRefundedAfterAddType() public {
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));

        uint256 balanceBefore = address(this).balance;
        hub.fixtureAdd{value: 10}("Widget", address(implV1));
        uint256 balanceAfter = address(this).balance;

        assertEq(balanceBefore - balanceAfter, 9, "Should spend 9 wei, refund 1");
    }

    // ══════════════════════════════════════════════════════════
    //  34. Hub can receive plain ETH
    // ══════════════════════════════════════════════════════════

    function testHubCanReceiveEth() public {
        (bool ok,) = address(hub).call{value: 1 ether}("");
        assertTrue(ok, "Hub should accept ETH via receive()");
        assertEq(address(hub).balance, 1 ether);
    }

    // ══════════════════════════════════════════════════════════
    //  35. Upgrade with ETH but no active satellites reverts
    // ══════════════════════════════════════════════════════════

    function testUpgradeWithEthButNoActiveSatellitesReverts() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0); // deactivate
        hub.addContractType("Widget", address(implV1));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureUpgrade{value: 1}("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  36. Upgrade with zero ETH and no active satellites reverts
    // ══════════════════════════════════════════════════════════

    function testUpgradeWithZeroEthAndNoSatellitesReverts() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0);
        hub.addContractType("Widget", address(implV1));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  37. Upgrade after all satellites removed reverts
    // ══════════════════════════════════════════════════════════

    function testUpgradeAfterAllSatellitesRemovedReverts() public {
        hub.registerSatellite(10, address(noopSatellite));
        NoopRecipient noop2 = new NoopRecipient();
        hub.registerSatellite(20, address(noop2));
        hub.removeSatellite(0);
        hub.removeSatellite(1);

        hub.addContractType("Widget", address(implV1));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureUpgrade("Widget", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  38. Re-register after remove dispatches to new entry
    // ══════════════════════════════════════════════════════════

    function testReRegisterAfterRemove() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0);
        hub.registerSatellite(42, address(noopSatellite)); // re-register as new entry

        hub.addContractType("Widget", address(implV1));
        hub.fixtureUpgrade("Widget", address(implV2), "v2");

        // Only index 1 is active, index 0 is inactive
        assertEq(mailbox.dispatchedCount(), 1, "Only the re-registered entry should dispatch");
    }

    // ══════════════════════════════════════════════════════════
    //  39. Hub upgrade unknown type reverts
    // ══════════════════════════════════════════════════════════

    function testHubUpgradeUnknownTypeReverts() public {
        vm.expectRevert(PoaManager.TypeUnknown.selector);
        hub.fixtureUpgrade("NonExistent", address(implV2), "v2");
    }

    // ══════════════════════════════════════════════════════════
    //  40. Hub add duplicate type reverts
    // ══════════════════════════════════════════════════════════

    function testHubAddDuplicateTypeReverts() public {
        hub.addContractType("Widget", address(implV1));

        vm.expectRevert(PoaManager.TypeExists.selector);
        hub.addContractType("Widget", address(implV2));
    }

    // ══════════════════════════════════════════════════════════
    //  41. renounceOwnership reverts
    // ══════════════════════════════════════════════════════════

    function testRenounceOwnershipReverts() public {
        vm.expectRevert(PoaManagerHub.CannotRenounce.selector);
        hub.renounceOwnership();
    }

    // ══════════════════════════════════════════════════════════
    //  42. transferPoaManagerOwnership works
    // ══════════════════════════════════════════════════════════

    function testTransferPoaManagerOwnership() public {
        address newOwner = address(0xCAFE);
        hub.transferPoaManagerOwnership(newOwner);
        assertEq(pm.owner(), newOwner, "PM ownership should transfer");
    }

    // ══════════════════════════════════════════════════════════
    //  43. Non-owner cannot transferPoaManagerOwnership
    // ══════════════════════════════════════════════════════════

    function testNonOwnerCannotTransferPoaManagerOwnership() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.transferPoaManagerOwnership(address(0xCAFE));
    }

    // ══════════════════════════════════════════════════════════
    //  44. transferPoaManagerOwnership reverts on zero address
    // ══════════════════════════════════════════════════════════

    function testTransferPoaManagerOwnershipRevertsZeroAddress() public {
        vm.expectRevert(PoaManagerHub.ZeroAddress.selector);
        hub.transferPoaManagerOwnership(address(0));
    }

    // ══════════════════════════════════════════════════════════
    //  45. ETH refund preserves pre-existing balance
    // ══════════════════════════════════════════════════════════

    function testEthRefundPreservesPreExistingBalance() public {
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));
        hub.addContractType("Widget", address(implV1));

        // Pre-fund the Hub with ETH (simulating Hyperlane refunds)
        vm.deal(address(hub), 5 ether);

        uint256 callerBefore = address(this).balance;
        hub.fixtureUpgrade{value: 10}("Widget", address(implV2), "v2");
        uint256 callerAfter = address(this).balance;

        // Caller should only get back the 1 wei remainder (10 % 3 = 1), not the 5 ether
        assertEq(callerBefore - callerAfter, 9, "Caller spends 9 wei (3 per satellite)");
        assertEq(address(hub).balance, 5 ether, "Pre-existing 5 ether must remain in hub");
    }

    // ══════════════════════════════════════════════════════════
    //  Admin Call Passthrough
    // ══════════════════════════════════════════════════════════

    function testHubAdminCallPassthrough() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.adminCall(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 99));
        assertEq(target.value(), 99);
    }

    function testHubAdminCallOnlyOwner() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.adminCall(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 99));
    }

    // ══════════════════════════════════════════════════════════
    //  46. adminCallCrossChain executes local AND dispatches
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainExecutesLocalAndDispatches() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.registerSatellite(42, address(noopSatellite));

        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 123));

        // Local target state changed
        assertEq(target.value(), 123, "Local target should be updated");
        // One dispatch to the satellite
        assertEq(mailbox.dispatchedCount(), 1, "Should dispatch to 1 satellite");
    }

    // ══════════════════════════════════════════════════════════
    //  47. adminCallCrossChain payload encoding
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainPayloadEncoding() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.registerSatellite(42, address(noopSatellite));

        bytes memory data = abi.encodeWithSignature("setValueOnlyPM(uint256)", 55);
        hub.fixtureAdmin(address(target), data);

        (,, bytes memory body) = mailbox.dispatched(0);
        (, RemoteCommand.Envelope memory env) = abi.decode(body, (uint8, RemoteCommand.Envelope));
        assertEq(env.action.kind, 3);
        assertEq(env.action.target, address(target));
        assertEq(env.action.data, data);
        assertEq(env.action.returnHash, keccak256(""));
    }

    // ══════════════════════════════════════════════════════════
    //  48. adminCallCrossChain multiple satellites
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainMultipleSatellites() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));

        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 7));

        assertEq(mailbox.dispatchedCount(), 3, "All 3 active satellites should receive dispatch");
    }

    // ══════════════════════════════════════════════════════════
    //  49. adminCallCrossChain ETH fee distribution
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainEthFeeDistribution() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        NoopRecipient noop2 = new NoopRecipient();
        NoopRecipient noop3 = new NoopRecipient();
        hub.registerSatellite(10, address(noopSatellite));
        hub.registerSatellite(20, address(noop2));
        hub.registerSatellite(30, address(noop3));

        uint256 balanceBefore = address(this).balance;
        hub.fixtureAdmin{value: 10}(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));
        uint256 balanceAfter = address(this).balance;

        // 10 / 3 = 3 per satellite, 1 remainder refunded
        assertEq(balanceBefore - balanceAfter, 9, "Should spend 9 wei (3 per satellite), refund 1");
    }

    // ══════════════════════════════════════════════════════════
    //  50. adminCallCrossChain paused reverts
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainPausedReverts() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.registerSatellite(42, address(noopSatellite));
        hub.setPaused(true);

        vm.expectRevert(PoaManagerHub.IsPaused.selector);
        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));
    }

    // ══════════════════════════════════════════════════════════
    //  51. adminCallCrossChain only owner
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainOnlyOwner() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));

        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nonOwner));
        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));
    }

    // ══════════════════════════════════════════════════════════
    //  52. adminCallCrossChain no satellites reverts
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainNoSatellitesReverts() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 42));
    }

    // ══════════════════════════════════════════════════════════
    //  53. adminCallCrossChain emits event
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainEmitsEvent() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.registerSatellite(42, address(noopSatellite));

        bytes memory data = abi.encodeWithSignature("setValueOnlyPM(uint256)", 99);

        vm.expectEmit(true, false, false, true);
        emit PoaManagerHub.CrossChainAdminCallDispatched(address(target), data);
        hub.fixtureAdmin(address(target), data);
    }

    // ══════════════════════════════════════════════════════════
    //  54. adminCallCrossChain reverts when inner call reverts
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainRevertsWhenInnerCallReverts() public {
        RevertingTarget revertTarget = new RevertingTarget();
        hub.registerSatellite(42, address(noopSatellite));

        vm.expectRevert("always reverts");
        hub.fixtureAdmin(address(revertTarget), abi.encodeWithSignature("doRevert()"));

        // No dispatch should have occurred since local call reverted first
        assertEq(mailbox.dispatchedCount(), 0, "No dispatches when local call reverts");
    }

    // ══════════════════════════════════════════════════════════
    //  55. adminCallCrossChain with ETH + no active satellites reverts
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainWithEthNoSatellitesReverts() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureAdmin{value: 1 ether}(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));
    }

    // ══════════════════════════════════════════════════════════
    //  56. NoActiveSatellites: addContractTypeCrossChain with 0 satellites
    // ══════════════════════════════════════════════════════════

    function testAddContractTypeCrossChainNoSatellitesReverts() public {
        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureAdd("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  57. NoActiveSatellites: addContractTypeCrossChain after all removed
    // ══════════════════════════════════════════════════════════

    function testAddContractTypeCrossChainAllRemovedReverts() public {
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0);

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureAdd("Widget", address(implV1));
    }

    // ══════════════════════════════════════════════════════════
    //  58. NoActiveSatellites: adminCallCrossChain after all removed
    // ══════════════════════════════════════════════════════════

    function testAdminCallCrossChainAllRemovedReverts() public {
        MockAdminTargetHub target = new MockAdminTargetHub(address(pm));
        hub.registerSatellite(42, address(noopSatellite));
        hub.removeSatellite(0);

        vm.expectRevert(PoaManagerHub.NoActiveSatellites.selector);
        hub.fixtureAdmin(address(target), abi.encodeWithSignature("setValueOnlyPM(uint256)", 1));
    }

    // ══════════════════════════════════════════════════════════
    //  59. activeSatelliteCount tracks correctly across register/remove
    // ══════════════════════════════════════════════════════════

    function testActiveSatelliteCountTracking() public {
        assertEq(hub.activeSatelliteCount(), 0);

        hub.registerSatellite(10, address(noopSatellite));
        assertEq(hub.activeSatelliteCount(), 1);

        NoopRecipient noop2 = new NoopRecipient();
        hub.registerSatellite(20, address(noop2));
        assertEq(hub.activeSatelliteCount(), 2);

        hub.removeSatellite(0);
        assertEq(hub.activeSatelliteCount(), 1);

        hub.removeSatellite(1);
        assertEq(hub.activeSatelliteCount(), 0);

        // Re-register
        hub.registerSatellite(10, address(noopSatellite));
        assertEq(hub.activeSatelliteCount(), 1);
    }

    // ══════════════════════════════════════════════════════════
    //  60. removeSatellite reverts on already-inactive satellite
    // ══════════════════════════════════════════════════════════

    function testRemoveSatelliteRevertsIfAlreadyInactive() public {
        hub.registerSatellite(10, address(noopSatellite));
        NoopRecipient noop2 = new NoopRecipient();
        hub.registerSatellite(20, address(noop2));

        hub.removeSatellite(0);
        assertEq(hub.activeSatelliteCount(), 1);

        // Double-remove must revert, not silently corrupt activeSatelliteCount
        vm.expectRevert(PoaManagerHub.SatelliteNotActive.selector);
        hub.removeSatellite(0);

        // Count unchanged — satellite 1 still active
        assertEq(hub.activeSatelliteCount(), 1);
    }

    // ══════════════════════════════════════════════════════════
    //  Helper: accept ETH refunds
    // ══════════════════════════════════════════════════════════

    receive() external payable {}
}

/// @dev Mock target that gates a function behind msg.sender == poaManager
contract MockAdminTargetHub {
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

/// @dev Mock target that always reverts
contract RevertingTarget {
    function doRevert() external pure {
        revert("always reverts");
    }
}
