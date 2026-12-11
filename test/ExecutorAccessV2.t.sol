// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";

import {Executor, IExecutor} from "../src/Executor.sol";
import {IHats} from "@hats-protocol/src/Interfaces/IHats.sol";
import {MockModuleAuthority} from "./mocks/MockModuleAuthority.sol";
import {MockHats} from "./mocks/MockHats.sol";

/// @title ExecutorAccessV2Test
/// @notice Authority repoints require matching executor ownership, and zero cannot restore Hats.
contract ExecutorAccessV2Test is Test {
    Executor exec;
    MockHats legacyHats;

    address owner = address(this);
    address governance = address(0x6041);
    address authorityA = address(0xA401);
    address authorityB = address(0xB402);
    address stranger = address(0xBAD);

    event HatsRepointed(address indexed hats);

    function setUp() public {
        legacyHats = new MockHats();
        Executor impl = new Executor();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(impl), address(this));
        exec = Executor(payable(address(new BeaconProxy(address(beacon), ""))));
        exec.initialize(owner);
        authorityA = address(new MockModuleAuthority(address(legacyHats), address(exec)));
        authorityB = address(new MockModuleAuthority(address(legacyHats), address(exec)));
        // First-time governor set (owner path).
        exec.setCaller(governance);
    }

    /*───────────────────── Default / legacy ─────────────────────*/
    function testFreshExecutorHasNoAuthority() public {
        assertEq(address(exec.hats()), address(0));
        assertEq(exec.membershipAuthority(), address(0));
    }

    /*───────────────────── Repoint ─────────────────────*/
    function testRepointSwitchesHatsPointer() public {
        vm.expectEmit(true, false, false, false, address(exec));
        emit HatsRepointed(authorityA);
        exec.setMembershipAuthority(authorityA);

        assertEq(address(exec.hats()), authorityA, "hats() now resolves to the authority");
        assertEq(exec.membershipAuthority(), authorityA);
    }

    function testSecondRepointCannotRestoreLegacy() public {
        exec.setMembershipAuthority(authorityA);
        exec.setMembershipAuthority(authorityB);
        assertEq(address(exec.hats()), authorityB);
        assertEq(exec.membershipAuthority(), authorityB);

        // Zero cannot restore Hats or clear the current authority.
        vm.expectRevert(Executor.ZeroAddress.selector);
        exec.setMembershipAuthority(address(0));
        assertEq(exec.membershipAuthority(), authorityB);
    }

    /*───────────────────── Auth matrix ─────────────────────*/
    function testCannotRepointToAnotherOrgsAuthority() public {
        exec.setMembershipAuthority(authorityA);
        address foreignAuthority = address(new MockModuleAuthority(address(legacyHats), stranger));
        vm.expectRevert(Executor.UnauthorizedCaller.selector);
        exec.setMembershipAuthority(foreignAuthority);
        assertEq(exec.membershipAuthority(), authorityA);
    }

    function testMintRequiresAffirmativeAuthorityResult() public {
        exec.setMembershipAuthority(authorityA);
        exec.setHatMinterAuthorization(stranger, true);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        vm.mockCall(authorityA, abi.encodeWithSignature("mintHat(uint256,address)", 1, stranger), abi.encode(false));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Executor.UnexpectedReturn.selector, uint256(0)));
        exec.mintHatsForUser(stranger, ids);
    }

    function testUnmigratedLegacyHatsCannotMint() public {
        exec.setHatMinterAuthorization(stranger, true);
        // Model an upgraded V1 proxy: allowedCaller occupies the namespace base,
        // followed by the original Hats pointer. Assert the fixture before testing the gate.
        bytes32 hatsSlot = bytes32(uint256(keccak256("poa.executor.storage")) + 1);
        vm.store(address(exec), hatsSlot, bytes32(uint256(uint160(address(legacyHats)))));
        assertEq(address(exec.hats()), address(legacyHats), "fixture retains the nonzero V1 Hats pointer");
        assertEq(exec.allowedCaller(), governance, "fixture preserves governance");
        assertTrue(exec.isAuthorizedHatMinter(stranger), "fixture preserves the authorized minter");
        assertEq(exec.membershipAuthority(), address(0));
        exec.renounceOwnership();
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        vm.prank(stranger);
        vm.expectRevert(Executor.ZeroAddress.selector);
        exec.mintHatsForUser(stranger, ids);
        assertFalse(legacyHats.isWearerOfHat(stranger, 1));

        // A surviving org can still cut over through governance after ownership is renounced.
        // Use separate membership state so a legacy fallback cannot satisfy the positive check.
        MockHats authorityMembers = new MockHats();
        address authority = address(new MockModuleAuthority(address(authorityMembers), address(exec)));
        vm.prank(governance);
        exec.setMembershipAuthority(authority);
        assertEq(address(exec.hats()), authority);
        assertEq(exec.membershipAuthority(), authority);
        assertEq(exec.allowedCaller(), governance);
        assertTrue(exec.isAuthorizedHatMinter(stranger));
        vm.prank(stranger);
        exec.mintHatsForUser(stranger, ids);
        assertTrue(authorityMembers.isWearerOfHat(stranger, 1), "mint routed through the current authority");
        assertFalse(legacyHats.isWearerOfHat(stranger, 1), "legacy Hats never receive the mint");
    }

    function testOwnerCanRepoint() public {
        exec.setMembershipAuthority(authorityA); // owner == address(this)
        assertEq(address(exec.hats()), authorityA);
    }

    function testAllowedCallerCanRepoint() public {
        vm.prank(governance);
        exec.setMembershipAuthority(authorityA);
        assertEq(address(exec.hats()), authorityA);
    }

    function testStrangerCannotRepoint() public {
        vm.prank(stranger);
        vm.expectRevert(Executor.UnauthorizedCaller.selector);
        exec.setMembershipAuthority(authorityA);
    }

    /*───────────────────── Self-target via execute() (renounced-org path) ─────────────────────*/
    function testGovernanceSelfTargetRepoint() public {
        // Simulate a renounced org: governance batches a self-call to repoint hats.
        IExecutor.Call[] memory batch = new IExecutor.Call[](1);
        batch[0] = IExecutor.Call({
            target: address(exec), value: 0, data: abi.encodeCall(Executor.setMembershipAuthority, (authorityA))
        });
        vm.prank(governance);
        exec.execute(1, batch);
        assertEq(address(exec.hats()), authorityA, "self-targeted repoint applied");
    }

    function testNonAllowlistedSelfTargetStillReverts() public {
        // renounceOwnership() is outside the self-target allowlist → TargetSelf even for governance.
        IExecutor.Call[] memory batch = new IExecutor.Call[](1);
        batch[0] =
            IExecutor.Call({target: address(exec), value: 0, data: abi.encodeWithSignature("renounceOwnership()")});
        vm.prank(governance);
        vm.expectRevert(Executor.TargetSelf.selector);
        exec.execute(1, batch);
    }
}
