// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.30;

import "forge-std/Test.sol";
import {IMembershipAuthority} from "../src/interfaces/IMembershipAuthority.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Executor, IExecutor} from "../src/Executor.sol";
import {HybridVoting} from "../src/HybridVoting.sol";
import {VotingErrors} from "../src/libs/VotingErrors.sol";
import {AccessV2PermKeys} from "../src/libs/AccessV2PermKeys.sol";
import {MockModuleAuthority} from "./mocks/MockModuleAuthority.sol";
import {MockHats} from "./mocks/MockHats.sol";

contract GovernancePolicyTarget {
    address public lastCaller;
    uint256 public value;

    function change(uint256 next) external returns (uint256) {
        lastCaller = msg.sender;
        value = next;
        return next;
    }

    function changeWithData(uint256 next) external returns (bytes memory) {
        value = next;
        return abi.encode(next, msg.sender);
    }

    function decline() external pure returns (bool) {
        return false;
    }
}

/// @notice Production call shape: a renounced Executor proxy receives a real winning governor ballot.
contract GovernancePolicyTest is Test {
    Executor internal executor;
    HybridVoting internal gov;
    GovernancePolicyTarget internal target;
    MockModuleAuthority internal authority;
    address internal constant ALICE = address(0xa1);
    address internal constant BOB = address(0xb2);
    uint256[] internal subjects;

    function setUp() public {
        vm.warp(100);
        executor = Executor(
            payable(address(
                    new ERC1967Proxy(address(new Executor()), abi.encodeCall(Executor.initialize, (address(this))))
                ))
        );
        MockHats hats = new MockHats();
        subjects.push(1);
        hats.mintHat(1, ALICE);
        hats.mintHat(1, BOB);
        HybridVoting.ClassConfig[] memory classes = new HybridVoting.ClassConfig[](1);
        classes[0] = HybridVoting.ClassConfig(HybridVoting.ClassStrategy.DIRECT, 100, false, 0, address(0), subjects);
        gov = HybridVoting(
            address(
                new ERC1967Proxy(
                    address(new HybridVoting()),
                    abi.encodeCall(HybridVoting.initialize, (address(executor), 50, 0, classes))
                )
            )
        );
        authority = new MockModuleAuthority(address(hats), address(executor));
        authority.setSubjects(AccessV2PermKeys.HV_CREATE, subjects);
        executor.configureModule(address(gov), abi.encodeCall(gov.setMembershipAuthority, (address(authority))));
        executor.setCaller(address(gov));
        executor.renounceOwnership();
        target = new GovernancePolicyTarget();
    }

    function _create(IExecutor.Call[] memory calls) internal returns (uint256 id) {
        id = gov.proposalsCount();
        IExecutor.Call[][] memory actions = new IExecutor.Call[][](2);
        actions[0] = calls;
        vm.prank(ALICE);
        gov.createProposal("Change", bytes32(0), 10, 2, actions, new uint256[](0));
    }

    function _single(address to, bytes memory data) internal pure returns (IExecutor.Call[] memory calls) {
        calls = new IExecutor.Call[](1);
        calls[0] = IExecutor.Call(to, 0, data);
    }

    function _vote(address voter, uint256 id, uint8 option) internal {
        uint8[] memory idx = new uint8[](1);
        idx[0] = option;
        uint8[] memory weights = new uint8[](1);
        weights[0] = 100;
        vm.prank(voter);
        gov.vote(id, idx, weights);
    }

    function _approve(IExecutor.Call[] memory calls) internal returns (uint256 id) {
        id = _create(calls);
        _vote(ALICE, id, 0);
        _vote(BOB, id, 0);
    }

    function _finish(uint256 id) internal {
        vm.warp(gov.proposalEndTimestamp(id) + 1);
        gov.announceWinner(id);
    }

    function testCheckedActionAndPostconditionRunFromProxyAsSoonAsVotingClosesByDefault() public {
        IExecutor.Call[] memory actions = new IExecutor.Call[](2);
        actions[0] = IExecutor.Call(
            address(executor),
            0,
            abi.encodeCall(
                executor.checkedCall,
                (address(target), abi.encodeCall(target.change, (42)), keccak256(abi.encode(uint256(42))))
            )
        );
        actions[1] = IExecutor.Call(
            address(executor),
            0,
            abi.encodeCall(
                executor.assertState,
                (address(target), abi.encodeWithSignature("lastCaller()"), keccak256(abi.encode(address(executor))))
            )
        );
        uint256 id = _approve(actions);
        vm.warp(gov.proposalEndTimestamp(id));
        vm.expectRevert(VotingErrors.VotingOpen.selector);
        gov.announceWinner(id);
        _finish(id);
        assertEq(target.value(), 42);
        assertEq(target.lastCaller(), address(executor));
        vm.expectRevert(VotingErrors.AlreadyExecuted.selector);
        gov.announceWinner(id);
    }

    function testFalseOrMissingTargetRollsBackPriorActionAndPreservesNativePayments() public {
        vm.deal(address(executor), 3 ether);
        address recipient = address(0x5678);
        IExecutor.Call[] memory actions = new IExecutor.Call[](2);
        actions[0] = IExecutor.Call(recipient, 1 ether, "");
        actions[1] = IExecutor.Call(address(target), 0, abi.encodeCall(target.decline, ()));
        _finish(_approve(actions));
        assertEq(recipient.balance, 0, "false return rolls back prior transfer");
        actions[1] = IExecutor.Call(recipient, 0, abi.encodeCall(target.decline, ()));
        _finish(_approve(actions));
        assertEq(recipient.balance, 0, "contract action requires code");
        actions[1] = IExecutor.Call(
            address(executor),
            0,
            abi.encodeCall(
                executor.assertState,
                (address(target), abi.encodeWithSignature("value()"), keccak256(abi.encode(uint256(0))))
            )
        );
        _finish(_approve(actions));
        assertEq(recipient.balance, 1 ether);
    }

    function testAtomicPostconditionControlsWhetherStateTransitionCommits() public {
        bytes memory change = abi.encodeCall(target.change, (77));
        bytes memory query = abi.encodeWithSignature("value()");
        uint256 id = _approve(
            _single(
                address(executor),
                abi.encodeCall(
                    executor.callWithPostcondition,
                    (
                        address(target),
                        change,
                        Executor.WriteResult.ExactHash,
                        keccak256(abi.encode(uint256(77))),
                        query,
                        keccak256(abi.encode(uint256(99)))
                    )
                )
            )
        );
        _finish(id);
        assertEq(target.value(), 0);
        id = _approve(
            _single(
                address(executor),
                abi.encodeCall(
                    executor.callWithPostcondition,
                    (
                        address(target),
                        change,
                        Executor.WriteResult.ExactHash,
                        keccak256(abi.encode(uint256(77))),
                        query,
                        keccak256(abi.encode(uint256(77)))
                    )
                )
            )
        );
        _finish(id);
        assertEq(target.value(), 77);
        assertEq(target.lastCaller(), address(executor));
    }

    function testDynamicWritePolicyChecksStateAndAcceptsCanonicalBytes() public {
        bytes memory data = abi.encodeCall(
            executor.callWithPostcondition,
            (
                address(target),
                abi.encodeCall(target.changeWithData, (19)),
                Executor.WriteResult.Dynamic,
                bytes32(0),
                abi.encodeWithSignature("value()"),
                keccak256(abi.encode(uint256(19)))
            )
        );
        _finish(_approve(_single(address(executor), data)));
        assertEq(target.value(), 19);
    }

    function testWritePolicyChecksResponseEvenWhenPostconditionAlreadyHolds() public {
        IExecutor.Call[] memory actions = new IExecutor.Call[](2);
        actions[0] = IExecutor.Call(address(0xcafe), 1 ether, "");
        vm.deal(address(executor), 1 ether);
        for (uint256 i; i < 2; ++i) {
            Executor.WriteResult policy = i == 0 ? Executor.WriteResult.ExactHash : Executor.WriteResult.Dynamic;
            actions[1] = IExecutor.Call(
                address(executor),
                0,
                abi.encodeCall(
                    executor.callWithPostcondition,
                    (
                        address(target),
                        abi.encodeCall(target.decline, ()),
                        policy,
                        i == 0 ? keccak256(abi.encode(true)) : bytes32(0),
                        abi.encodeWithSignature("value()"),
                        keccak256(abi.encode(uint256(0)))
                    )
                )
            );
            _finish(_approve(actions));
            assertEq(address(executor).balance, 1 ether);
        }
    }

    function testLegacyPendingBindingBallotRequiresReproposal() public {
        uint256 id = _approve(_single(address(gov), abi.encodeCall(gov.pause, ())));
        // A legacy proxy retains its original proposal array but has no entry in the new namespace.
        uint256 firstSlot = uint256(keccak256(abi.encode(id, keccak256("poa.voting.binding.policy.v1"))));
        // Snapshot occupies five words including the snapshotted execution times.
        for (uint256 offset; offset < 5; ++offset) {
            vm.store(address(gov), bytes32(firstSlot + offset), bytes32(0));
        }
        vm.warp(gov.proposalEndTimestamp(id) + 2 days);
        vm.expectRevert(VotingErrors.ReproposalRequired.selector);
        gov.announceWinner(id);
    }

    function testSnapshotPreservesThresholdAndQuorumAcrossGovernanceUpdate() public {
        IExecutor.Call[] memory edits = new IExecutor.Call[](2);
        edits[0] = IExecutor.Call(
            address(gov), 0, abi.encodeCall(gov.setConfig, (HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(3))))
        );
        edits[1] = IExecutor.Call(
            address(gov), 0, abi.encodeCall(gov.setConfig, (HybridVoting.ConfigKey.THRESHOLD, abi.encode(uint8(80))))
        );
        uint256 change = _approve(edits);
        uint256 pending = _create(_single(address(gov), abi.encodeCall(gov.pause, ())));
        _vote(ALICE, pending, 0);
        _finish(change);
        assertEq(gov.quorum(), 3);
        assertEq(gov.proposalPolicy(pending).quorum, 0);
        assertEq(gov.proposalPolicy(pending).threshold, 50);
        gov.announceWinner(pending);
        assertTrue(gov.paused());
    }

    function testDefaultBindingBallotRequiresARejectOptionAndUsesExistingHybridMinimum() public {
        IExecutor.Call[] memory call = _single(address(gov), abi.encodeCall(gov.pause, ()));
        IExecutor.Call[][] memory options = new IExecutor.Call[][](1);
        options[0] = call;
        vm.startPrank(ALICE);
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.createProposal("One", bytes32(0), 1440, 1, options, new uint256[](0));
        options = new IExecutor.Call[][](2);
        options[0] = call;
        options[1] = call;
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.createProposal("All execute", bytes32(0), 1440, 2, options, new uint256[](0));
        options[1] = new IExecutor.Call[](0);
        vm.expectRevert(VotingErrors.DurationOutOfRange.selector);
        gov.createProposal("Short", bytes32(0), 9, 2, options, new uint256[](0));
        gov.createProposal("Ten minutes", bytes32(0), 10, 2, options, new uint256[](0));
        vm.stopPrank();
    }

    function testGovernanceCanSetBindingTimingForFutureBallotsOnly() public {
        IExecutor.Call[] memory action = _single(address(gov), abi.encodeCall(gov.pause, ()));
        uint256 open = _approve(action);
        assertEq(gov.proposalPolicy(open).executableAfter, gov.proposalEndTimestamp(open) + 1);
        assertEq(gov.proposalPolicy(open).expiresAt, 0);
        _finish(_approve(_single(address(gov), abi.encodeCall(gov.setBindingTiming, (30, 1 hours, 15 minutes)))));
        (uint32 minimum, uint32 delay, uint32 window) = gov.bindingTiming();
        assertEq(minimum, 30);
        assertEq(delay, 1 hours);
        assertEq(window, 15 minutes);

        IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
        options[0] = action;
        vm.startPrank(ALICE);
        vm.expectRevert(VotingErrors.DurationOutOfRange.selector);
        gov.createProposal("Short", 0, 29, 2, options, new uint256[](0));
        gov.createProposal("Signal", 0, 10, 2, new IExecutor.Call[][](0), subjects);
        uint256 pending = gov.proposalsCount();
        gov.createProposal("Binding", 0, 30, 2, options, new uint256[](0));
        vm.stopPrank();
        _vote(ALICE, pending, 0);
        vm.prank(address(executor));
        gov.setBindingTiming(0, 0, 0);
        uint256 ready = gov.proposalEndTimestamp(pending) + 1 hours;
        assertEq(gov.proposalPolicy(pending).executableAfter, ready);
        assertEq(gov.proposalPolicy(pending).expiresAt, ready + 15 minutes);
        vm.warp(ready - 1);
        vm.expectRevert(VotingErrors.ExecutionTooEarly.selector);
        gov.announceWinner(pending);
        vm.warp(ready + 15 minutes);
        gov.announceWinner(pending);
        assertTrue(gov.paused());

        vm.prank(address(executor));
        gov.unpause();
        vm.warp(ready + 365 days);
        gov.announceWinner(open);
        assertTrue(gov.paused(), "ballot opened before configuration has no expiry");
    }

    function testBindingTimingRequiresExecutorAndReachableVotingDuration() public {
        vm.prank(ALICE);
        vm.expectRevert(VotingErrors.Unauthorized.selector);
        gov.setBindingTiming(30, 1, 1);
        uint32 maximum = gov.MAX_DURATION();
        vm.prank(address(executor));
        vm.expectRevert(VotingErrors.DurationOutOfRange.selector);
        gov.setBindingTiming(maximum + 1, 0, 0);
    }

    function testUsedBindingGovernorCannotDropItsFinalClassRestriction() public {
        uint256 id = _approve(_single(address(gov), abi.encodeCall(gov.removeHatFromClass, (uint8(0), 1))));
        _finish(id);
        assertEq(gov.getClasses()[0].hatIds.length, 1, "class remains eligible for binding proposals");
    }

    function testActiveBindingClassesRequireExistingAuthoritySubjects() public {
        uint256 missing = 999;
        vm.mockCall(address(authority), abi.encodeWithSignature("electorateVersion(uint256)", missing), abi.encode(0));
        _create(_single(address(gov), abi.encodeCall(gov.pause, ())));
        vm.startPrank(address(executor));
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.setClassSubject(0, missing);
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.addHatToClass(0, missing);
        HybridVoting.ClassConfig[] memory replacement = gov.getClasses();
        replacement[0].hatIds[0] = missing;
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.setClasses(replacement);
        // A future class can be staged before activation; the active electorate is unchanged.
        gov.setClassSubject(1, missing);
        assertEq(gov.classSubjectOf(gov.classIdOfIndex(1)), missing);
        vm.stopPrank();
    }

    function testFirstBindingProposalRejectsUnknownStagedSubject() public {
        uint256 missing = 999;
        vm.mockCall(address(authority), abi.encodeWithSignature("electorateVersion(uint256)", missing), abi.encode(0));
        vm.prank(address(executor));
        gov.setClassSubject(0, missing);
        IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
        options[0] = _single(address(gov), abi.encodeCall(gov.pause, ()));
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        vm.prank(ALICE);
        gov.createProposal("Staged", bytes32(0), 1440, 2, options, new uint256[](0));
        vm.prank(address(executor));
        gov.setClassSubject(0, 1);
        _create(options[0]);
    }

    function testOlderRevisionApiUsesExplicitSubjectExistence() public {
        uint256 missing = 999;
        vm.mockCall(address(authority), abi.encodeWithSignature("electorateVersion(uint256)", 0), abi.encode(123));
        IMembershipAuthority.SubjectInfo memory subject;
        vm.mockCall(address(authority), abi.encodeCall(IMembershipAuthority.getSubject, (missing)), abi.encode(subject));
        subject.exists = true;
        vm.mockCall(address(authority), abi.encodeCall(IMembershipAuthority.getSubject, (1)), abi.encode(subject));
        _create(_single(address(gov), abi.encodeCall(gov.pause, ())));
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        vm.prank(address(executor));
        gov.setClassSubject(0, missing);
    }

    function testInitiallyUnboundClassCannotAuthorizeBindingAction() public {
        vm.prank(address(executor));
        gov.removeHatFromClass(0, 1);
        IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
        options[0] = _single(address(gov), abi.encodeCall(gov.pause, ()));
        vm.prank(ALICE);
        vm.expectRevert(VotingErrors.InvalidBindingBallot.selector);
        gov.createProposal("Unbound", bytes32(0), 1440, 2, options, new uint256[](0));
    }

    function testConfiguredTwoVoterQuorumAndTiePreventAction() public {
        vm.prank(address(executor));
        gov.setConfig(HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(2)));
        IExecutor.Call[] memory action = _single(address(gov), abi.encodeCall(gov.pause, ()));
        uint256 noQuorum = _create(action);
        _vote(ALICE, noQuorum, 0);
        uint256 rejected = _create(action);
        _vote(ALICE, rejected, 0);
        _vote(BOB, rejected, 1);
        uint256 approved = _approve(action);
        vm.warp(gov.proposalEndTimestamp(approved) + 2 days);
        (, bool valid) = gov.announceWinner(noQuorum);
        assertFalse(valid);
        (, valid) = gov.announceWinner(rejected);
        assertFalse(valid);
        assertFalse(gov.paused());
        gov.announceWinner(approved);
        assertTrue(gov.paused());
    }

    function testBindingQuorumZeroStillRequiresAPositiveVote() public {
        uint256 id = _create(_single(address(gov), abi.encodeCall(gov.pause, ())));
        vm.warp(gov.proposalEndTimestamp(id) + 2 days);
        (, bool valid) = gov.announceWinner(id);
        assertFalse(valid);
        assertFalse(gov.paused());
    }

    function testOneVoterCanApproveWithExactlyConfiguredSupport() public {
        IExecutor.Call[][] memory options = new IExecutor.Call[][](3);
        options[0] = _single(address(gov), abi.encodeCall(gov.pause, ()));
        vm.prank(ALICE);
        gov.createProposal("Change", bytes32(0), 1440, 3, options, new uint256[](0));
        uint8[] memory indices = new uint8[](3);
        indices[1] = 1;
        indices[2] = 2;
        uint8[] memory weights = new uint8[](3);
        weights[0] = 50;
        weights[1] = 30;
        weights[2] = 20;
        vm.prank(ALICE);
        gov.vote(0, indices, weights);
        _finish(0);
        assertTrue(gov.paused());
    }

    function testElectorateChangeAndExpiryRequireFreshDecision() public {
        IExecutor.Call[] memory action = _single(address(gov), abi.encodeCall(gov.pause, ()));
        uint256 stale = _approve(action);
        authority.touchSubject(1);
        vm.warp(gov.proposalEndTimestamp(stale) + 2 days);
        vm.expectRevert(VotingErrors.ElectorateChanged.selector);
        gov.announceWinner(stale);
        vm.prank(address(executor));
        gov.setBindingTiming(0, 5 minutes, 3 hours);
        uint256 expired = _approve(action);
        vm.warp(gov.proposalEndTimestamp(expired) + 5 minutes + 3 hours + 1);
        vm.expectRevert(VotingErrors.ExecutionExpired.selector);
        gov.announceWinner(expired);
        assertFalse(gov.paused());
    }

    function testUnrelatedElectorateChangesPreserveBindingDecision() public {
        uint256 id = _approve(_single(address(gov), abi.encodeCall(gov.pause, ())));
        authority.touchSubject(42);
        _finish(id);
        assertTrue(gov.paused());
    }

    function testGovernorPauseAndPermissionlessRecovery() public {
        uint256 id = _approve(_single(address(gov), abi.encodeCall(gov.pause, ())));
        _finish(id);
        assertTrue(gov.paused());
        vm.expectRevert(VotingErrors.RecoveryTooEarly.selector);
        gov.recoverExpiredPause();
        vm.warp(block.timestamp + 2 days);
        gov.recoverExpiredPause();
        assertFalse(gov.paused());
    }

    function testRotationViaRenouncedProxyCanCancelAndAcceptBoundNomination() public {
        address next = address(new GovernancePolicyTarget());
        uint256 id = _approve(_single(address(executor), abi.encodeCall(executor.proposeCaller, (next))));
        _finish(id);
        (address pending,, uint256 nonce) = executor.pendingCallerChange();
        assertEq(pending, next);
        id = _approve(_single(address(executor), abi.encodeCall(executor.cancelCallerChange, ())));
        _finish(id);
        (pending,,) = executor.pendingCallerChange();
        assertEq(pending, address(0));
        id = _approve(_single(address(executor), abi.encodeCall(executor.proposeCaller, (next))));
        _finish(id);
        (, uint256 callerReady, uint256 newNonce) = executor.pendingCallerChange();
        assertGt(newNonce, nonce);
        id = _approve(_single(address(executor), abi.encodeCall(executor.acceptProposedCaller, (next, newNonce))));
        vm.warp(callerReady);
        gov.announceWinner(id);
        assertEq(executor.allowedCaller(), next);
    }
}
