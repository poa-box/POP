// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {PaymasterHub} from "../src/PaymasterHub.sol";
import {PaymasterHubLens} from "../src/PaymasterHubLens.sol";
import {PaymasterHubErrors} from "../src/libs/PaymasterHubErrors.sol";
import {PaymasterLiquidityLib} from "../src/libs/PaymasterLiquidityLib.sol";
import {PackedUserOperation} from "../src/interfaces/PackedUserOperation.sol";
import {MockEntryPoint, MockHats} from "./PaymasterHubSolidarity.t.sol";

contract PaymasterHubLegacyMigrationTest is Test {
    function _legacyImplementation() private returns (address implementation) {
        string memory fixture = vm.readFile("test/fixtures/legacy-paymaster.json");
        vm.etch(address(0xa9011), vm.parseJsonBytes(fixture, ".PaymasterAdminLib"));
        vm.etch(address(0xa9012), vm.parseJsonBytes(fixture, ".PaymasterFinanceLib"));
        vm.etch(address(0xa9013), vm.parseJsonBytes(fixture, ".PaymasterRuleLib"));
        vm.etch(address(0xa9014), vm.parseJsonBytes(fixture, ".PaymasterSponsorshipLib"));
        bytes memory creation = vm.parseJsonBytes(fixture, ".PaymasterHub");
        assembly ("memory-safe") {
            implementation := create(0, add(creation, 32), mload(creation))
        }
        assertGt(implementation.code.length, 0);
    }

    function testLegacyBeaconMigrationPreservesClaimsAndHistoricalDeficit() public {
        MockEntryPoint ep = new MockEntryPoint();
        MockHats hats = new MockHats();
        hats.mintHat(1, address(this));
        PoaManager manager = new PoaManager(address(0));
        UpgradeableBeacon beacon = new UpgradeableBeacon(_legacyImplementation(), address(this));
        PaymasterHub hub = PaymasterHub(
            payable(address(
                    new BeaconProxy(
                        address(beacon),
                        abi.encodeCall(PaymasterHub.initialize, (address(ep), address(hats), address(manager)))
                    )
                ))
        );
        bytes32 creditor = bytes32(uint256(1));
        bytes32 overdraft = bytes32(uint256(2));
        manager.adminCall(address(hub), abi.encodeCall(PaymasterHub.registerOrg, (creditor, 1, 1)));
        manager.adminCall(address(hub), abi.encodeCall(PaymasterHub.registerOrg, (overdraft, 1, 1)));
        hub.depositForOrg{value: 2 ether}(creditor);
        hub.depositForOrg{value: 1 ether}(overdraft);
        hub.donateToSolidarity{value: 1 ether}();

        // Model an already-reconciled historical overdraft with the real legacy packed layout.
        bytes32 financials = keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.financials")) - 1));
        vm.store(
            address(hub), keccak256(abi.encode(overdraft, financials)), bytes32((uint256(2 ether) << 128) | 1 ether)
        );
        assertEq(hub.getOrgFinancials(overdraft).spent, 2 ether);
        vm.prank(address(hub));
        ep.withdrawTo(payable(address(this)), 2 ether);

        beacon.upgradeTo(address(new PaymasterHub()));
        PaymasterHubLens lens = new PaymasterHubLens(address(hub));
        PackedUserOperation memory op;
        (bool valid, string memory reason) = lens.wouldValidate(creditor, op, 1);
        assertFalse(valid);
        assertEq(reason, "AccountingNotInitialized");
        vm.expectRevert(PaymasterLiquidityLib.AccountingNotInitialized.selector);
        hub.depositForOrg{value: 1}(overdraft);

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = creditor;
        ids[1] = overdraft;
        bytes32 digest = keccak256(abi.encode(block.chainid, address(hub), address(ep), uint256(1 ether)));
        digest = keccak256(abi.encode(digest, creditor, uint256(2 ether), uint256(0)));
        digest = keccak256(abi.encode(digest, overdraft, uint256(1 ether), uint256(2 ether)));
        bytes memory activate = abi.encodeCall(PaymasterHub.initializeLiquidity, (ids, digest));
        vm.expectRevert(PaymasterHubErrors.InsufficientFunds.selector);
        manager.adminCall(address(hub), activate);

        ep.depositTo{value: 1 ether}(address(hub));
        manager.adminCall(address(hub), activate);
        (bool active, uint256 claims, uint256 fund, uint256 deposit) = hub.getLiquidity();
        assertTrue(active);
        assertEq(claims, 2 ether);
        assertEq(fund, 1 ether);
        assertEq(deposit, 3 ether);
        assertEq(hub.getOrgFinancials(overdraft).spent, 2 ether);

        hub.depositForOrg{value: 1.5 ether}(overdraft);
        (, claims,,) = hub.getLiquidity();
        assertEq(claims, 2.5 ether);
        hub.withdrawOrgDeposit(overdraft, payable(address(this)), 0.5 ether);
        manager.adminCall(
            address(hub), abi.encodeCall(PaymasterHub.withdrawSolidarity, (payable(address(this)), 1 ether))
        );
        (, claims, fund, deposit) = hub.getLiquidity();
        assertEq(claims, 2 ether);
        assertEq(fund, 0);
        assertEq(deposit, 3 ether);
    }

    function testMissedLegacyOrgMustBackItsOwnClaimBeforeUsingThePool() public {
        MockEntryPoint ep = new MockEntryPoint();
        MockHats hats = new MockHats();
        hats.mintHat(1, address(this));
        PoaManager manager = new PoaManager(address(0));
        UpgradeableBeacon beacon = new UpgradeableBeacon(_legacyImplementation(), address(this));
        PaymasterHub hub = PaymasterHub(
            payable(address(
                    new BeaconProxy(
                        address(beacon),
                        abi.encodeCall(PaymasterHub.initialize, (address(ep), address(hats), address(manager)))
                    )
                ))
        );
        bytes32 cold = bytes32(uint256(7));
        manager.adminCall(address(hub), abi.encodeCall(hub.registerOrg, (cold, 1, 1)));
        hub.depositForOrg{value: 1 ether}(cold);
        beacon.upgradeTo(address(new PaymasterHub()));
        bytes32 digest = keccak256(abi.encode(block.chainid, address(hub), address(ep), uint256(0)));
        manager.adminCall(address(hub), abi.encodeCall(hub.initializeLiquidity, (new bytes32[](0), digest)));
        vm.expectRevert(PaymasterLiquidityLib.OrgReconciliationRequired.selector);
        hub.withdrawOrgDeposit(cold, payable(address(this)), 1);
        vm.expectRevert(PaymasterLiquidityLib.OrgReconciliationRequired.selector);
        hub.depositForOrg{value: 1}(cold);
        assertEq(hub.previewOrgFunding(cold, 1), PaymasterLiquidityLib.OrgReconciliationRequired.selector);
        vm.prank(address(hub));
        ep.withdrawTo(payable(address(this)), 1);
        vm.expectRevert(PaymasterHubErrors.InsufficientFunds.selector);
        hub.reconcileLegacyOrg(cold);
        ep.depositTo{value: 1}(address(hub));
        hub.reconcileLegacyOrg(cold);
        hub.reconcileLegacyOrg(cold);
        (, uint256 claims,,) = hub.getLiquidity();
        assertEq(claims, 1 ether);
        hub.withdrawOrgDeposit(cold, payable(address(this)), 1 ether);
        (, claims,,) = hub.getLiquidity();
        assertEq(claims, 0);
    }

    receive() external payable {}
}
