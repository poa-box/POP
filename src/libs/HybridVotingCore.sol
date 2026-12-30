// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.30;

import "../HybridVoting.sol";
import "./VotingErrors.sol";
import {BallotPolicy, IBlockVotes} from "./BallotPolicy.sol";
import "./VotingMath.sol";
import {IExecutor} from "../Executor.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMembershipAuthority} from "../interfaces/IMembershipAuthority.sol";

library HybridVotingCore {
    bytes32 private constant _STORAGE_SLOT = keccak256("poa.hybridvoting.v2.storage");

    event VoteCast(
        uint256 indexed id,
        address indexed voter,
        uint8[] idxs,
        uint8[] weights,
        uint256[] classRawPowers,
        uint64 timestamp
    );
    event Winner(uint256 indexed id, uint256 indexed winningIdx, bool valid, bool executed, uint64 timestamp);
    event ProposalExecuted(uint256 indexed id, uint256 indexed winningIdx, uint256 numCalls);
    event ProposalExecutionFailed(uint256 indexed id, uint256 indexed winningIdx, bytes reason);

    function _layout() private pure returns (HybridVoting.Layout storage s) {
        bytes32 slot = _STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @dev Effective voter-count quorum honouring any V2 override (H-2):
    ///      - no override (0) → global quorum.
    ///      - override + executable (any non-empty batch) → max(global, override) (raise-only).
    ///      - override + non-executable poll → override (may lower for small-group signals).
    function _effectiveQuorum(HybridVoting.Layout storage l, HybridVoting.Proposal storage p, uint256 id)
        internal
        view
        returns (uint32)
    {
        uint32 baseline = BallotPolicy.layout().snapshots[id].threshold == 0
            ? l.quorum
            : BallotPolicy.layout().snapshots[id].quorum;
        uint32 ov = l.proposalQuorumOverride[id];
        if (ov == 0) return baseline;
        uint256 n = p.batches.length;
        for (uint256 i; i < n;) {
            if (p.batches[i].length > 0) {
                // executable: override can only raise the bar
                return ov > baseline ? ov : baseline;
            }
            unchecked {
                ++i;
            }
        }
        // non-executable signal poll: override replaces the global quorum
        return ov;
    }

    /// @dev Track only authority subjects in the frozen class configuration. Empty classes can
    ///      occur only on signal polls. Subject/version ordering is stable within a binding ballot.
    function electorateRevision(HybridVoting.Layout storage l, uint256 id) internal view returns (uint256) {
        IMembershipAuthority authority = IMembershipAuthority(l.membershipAuthority);
        HybridVoting.ClassConfig[] storage classes = l._proposals[id].classesSnapshot;
        bytes32 revision;
        for (uint256 c; c < classes.length; ++c) {
            uint256 bound = l.proposalClassSubjects[id][c];
            if (bound != 0) {
                revision = keccak256(abi.encode(revision, bound, authority.electorateVersion(bound)));
            } else {
                for (uint256 n; n < classes[c].hatIds.length; ++n) {
                    uint256 subject = classes[c].hatIds[n];
                    revision = keccak256(abi.encode(revision, subject, authority.electorateVersion(subject)));
                }
            }
        }
        return uint256(revision);
    }

    function _checkElectorate(HybridVoting.Layout storage l, uint256 id, BallotPolicy.Snapshot storage p) private view {
        if (
            p.binding
                && (p.authority != l.membershipAuthority
                    || p.executor != address(l.executor)
                    || p.electorateVersion != electorateRevision(l, id))
        ) revert VotingErrors.ElectorateChanged();
    }

    function vote(uint256 id, uint8[] calldata idxs, uint8[] calldata weights) external {
        if (idxs.length != weights.length) revert VotingErrors.LengthMismatch();
        if (block.timestamp > _layout()._proposals[id].endTimestamp) revert VotingErrors.VotingExpired();

        HybridVoting.Layout storage l = _layout();
        HybridVoting.Proposal storage p = l._proposals[id];
        address voter = msg.sender;
        // Authority membership and activation gate are mandatory.
        address a = l.membershipAuthority;
        if (a == address(0)) revert VotingErrors.ZeroAddress();
        // Authority-path anti-packing anchor: only members active AT OR BEFORE creation may vote.
        BallotPolicy.Snapshot storage policy = BallotPolicy.layout().snapshots[id];
        _checkElectorate(l, id, policy);
        uint64 createdAt = l.proposalCreatedAt[id];

        // Check poll-level restrictions. `pollHatIds` are opaque uint256 ids (Hats ids on the legacy
        // path, adopted-verbatim subject ids on the authority path); the id-agnostic scan is reused.
        if (p.restricted) {
            bool hasAllowedHat = false;
            uint256 len = p.pollHatIds.length;
            for (uint256 i = 0; i < len;) {
                bool ok = VotingMath.activationOk(
                    IMembershipAuthority(a).activeMemberSince(p.pollHatIds[i], voter), createdAt
                );
                if (ok) {
                    hasAllowedHat = true;
                    break;
                }
                unchecked {
                    ++i;
                }
            }
            if (!hasAllowedHat) revert VotingErrors.RoleNotAllowed();
        }

        if (p.hasVoted[voter]) revert VotingErrors.AlreadyVoted();

        // Validate weights
        VotingMath.validateWeights(VotingMath.Weights({idxs: idxs, weights: weights, optionsLen: p.options.length}));

        // Calculate raw power for each class
        uint256 classCount = p.classesSnapshot.length;
        uint256[] memory classRawPowers = new uint256[](classCount);

        for (uint256 c; c < classCount;) {
            HybridVoting.ClassConfig memory cls = p.classesSnapshot[c];
            uint256 rawPower;
            bool member = (!policy.binding && voter == address(l.executor))
                || _classMemberAuthority(l, a, id, c, cls, voter, createdAt);
            rawPower = member ? _classPower(voter, cls, policy) : 0;
            classRawPowers[c] = rawPower;
            p.classTotalsRaw[c] += rawPower;
            unchecked {
                ++c;
            }
        }

        // Reject voters with zero power across all classes (prevents quorum inflation via Sybil)
        {
            bool hasAnyPower = false;
            for (uint256 c2; c2 < classCount;) {
                if (classRawPowers[c2] > 0) {
                    hasAnyPower = true;
                    break;
                }
                unchecked {
                    ++c2;
                }
            }
            if (!hasAnyPower) revert VotingErrors.Unauthorized();
        }

        // Accumulate deltas for each option
        uint256 len2 = weights.length;
        for (uint256 i; i < len2;) {
            uint8 ix = idxs[i];
            uint8 weight = weights[i];

            for (uint256 c; c < classCount;) {
                if (classRawPowers[c] > 0) {
                    uint256 delta = (classRawPowers[c] * weight) / 100;
                    if (delta > 0) {
                        uint256 newVal = p.options[ix].classRaw[c] + delta;
                        if (!VotingMath.fitsUint128(newVal)) revert VotingErrors.Overflow(); // L-03
                        p.options[ix].classRaw[c] = uint128(newVal);
                    }
                }
                unchecked {
                    ++c;
                }
            }
            unchecked {
                ++i;
            }
        }

        p.hasVoted[voter] = true;
        unchecked {
            p.voterCount++;
        }
        emit VoteCast(id, voter, idxs, weights, classRawPowers, uint64(block.timestamp));
    }

    /// @dev LEGACY (Hats) class power: hat-gated, byte-identical to pre-Access-v2 behaviour.

    /// @dev Authority-path class MEMBERSHIP predicate (§4). Resolution order:
    ///      1. the IMMUTABLE per-proposal subject snapshot `proposalClassSubjects[id][classIdx]` — a
    ///         ROLE resolves via its own acceptedAt, a GROUP via its EARLIEST qualifying member-role
    ///         activation, so a mid-vote group-packer is caught;
    ///      2. snapshot 0 (a legacy in-flight proposal, an unconfigured class, or the equalWeight
    ///         synthetic class) ⇒ treat `cls.hatIds` as adopted-verbatim subject ids (empty = OPEN
    ///         class, legacy parity) — each subject is activation-gated identically.
    ///      No LIVE `classSubject` read is consulted at vote time: the snapshot is the sole source of
    ///      truth, which is what makes the binding immutable across later setClassSubject edits.
    function _classMemberAuthority(
        HybridVoting.Layout storage l,
        address a,
        uint256 id,
        uint256 classIdx,
        HybridVoting.ClassConfig memory cls,
        address voter,
        uint64 createdAt
    ) internal view returns (bool) {
        uint256 sid = l.proposalClassSubjects[id][classIdx];
        if (sid != 0) {
            return VotingMath.activationOk(
                IMembershipAuthority(a).activeMemberSince(sid, voter),
                createdAt,
                BallotPolicy.layout().snapshots[id].binding
            );
        }
        uint256 n = cls.hatIds.length;
        if (n == 0) return true; // open class (legacy `cls.hatIds.length == 0` parity)
        for (uint256 i; i < n;) {
            if (VotingMath.activationOk(
                    IMembershipAuthority(a).activeMemberSince(cls.hatIds[i], voter),
                    createdAt,
                    BallotPolicy.layout().snapshots[id].binding
                )) {
                return true;
            }
            unchecked {
                ++i;
            }
        }
        return false;
    }

    /// @dev Binding weight is fixed at a completed block. Signal polls retain the legacy balance strategy.
    function _classPower(address voter, HybridVoting.ClassConfig memory cls, BallotPolicy.Snapshot storage policy)
        internal
        view
        returns (uint256)
    {
        if (cls.strategy == HybridVoting.ClassStrategy.DIRECT) {
            return 100;
        } else if (cls.strategy == HybridVoting.ClassStrategy.ERC20_BAL) {
            uint256 balance = policy.binding
                ? IBlockVotes(cls.asset).getPastVotes(voter, policy.voteBlock)
                : IERC20(cls.asset).balanceOf(voter);
            return VotingMath.powerPT(balance, cls.minBalance, cls.quadratic) * 100;
        }

        return 0;
    }

    function announceWinner(uint256 id) external returns (uint256 winner, bool valid) {
        HybridVoting.Layout storage l = _layout();
        HybridVoting.Proposal storage p = l._proposals[id];
        if (p.executed) revert VotingErrors.AlreadyExecuted();
        BallotPolicy.Snapshot storage policy = BallotPolicy.layout().snapshots[id];
        _checkElectorate(l, id, policy);
        // H-05 (issue #140): set `executed` up-front as an in-flight reentrancy lock (the
        // HybridVoting facade has no nonReentrant modifier, so `executed` is the only guard
        // during the external executor call). On a *reverting* execution we RESET it to false
        // below so the finalize stays retryable — the old code left it stuck true, permanently
        // bricking any proposal whose batch reverted transiently.
        p.executed = true;

        // Check if any votes were cast
        bool hasVotes = false;
        for (uint256 i; i < p.classTotalsRaw.length;) {
            if (p.classTotalsRaw[i] > 0) {
                hasVotes = true;
                break;
            }
            unchecked {
                ++i;
            }
        }

        if (!hasVotes) {
            emit Winner(id, 0, false, false, uint64(block.timestamp));
            return (0, false);
        }

        // Check quorum: minimum number of voters required (V2 override honoured, raise-only for
        // executable proposals — see _effectiveQuorum).
        uint32 eq = _effectiveQuorum(l, p, id);
        if (eq > 0 && p.voterCount < eq) {
            emit Winner(id, 0, false, false, uint64(block.timestamp));
            return (0, false);
        }

        // Build matrix for N-class winner calculation
        uint256 numOptions = p.options.length;
        uint256 numClasses = p.classesSnapshot.length;
        uint256[][] memory perOptionPerClassRaw = new uint256[][](numOptions);
        uint8[] memory slices = new uint8[](numClasses);

        for (uint256 opt; opt < numOptions;) {
            perOptionPerClassRaw[opt] = new uint256[](numClasses);
            for (uint256 cls; cls < numClasses;) {
                perOptionPerClassRaw[opt][cls] = p.options[opt].classRaw[cls];
                unchecked {
                    ++cls;
                }
            }
            unchecked {
                ++opt;
            }
        }

        for (uint256 cls; cls < numClasses;) {
            slices[cls] = p.classesSnapshot[cls].slicePct;
            unchecked {
                ++cls;
            }
        }

        // Use VotingMath to pick winner with N-class logic
        (winner, valid,,) = VotingMath.pickWinnerNSlices(
            perOptionPerClassRaw,
            p.classTotalsRaw,
            slices,
            policy.threshold == 0 ? l.thresholdPct : policy.threshold,
            true // The winning option must have a strict lead.
        );

        IExecutor.Call[] storage batch = p.batches[winner];
        bool didExecute = false;
        if (valid && batch.length > 0) {
            BallotPolicy.checkExecution(policy);
            // No self-target guard: a winning batch MAY target this HybridVoting proxy to change
            // its own onlyExecutor config (governance self-amendment — the intended mechanism).
            // Reentrancy is already prevented by the `executed` in-flight lock set above.
            try l.executor.execute(id, batch) {
                didExecute = true;
                emit ProposalExecuted(id, winner, batch.length);
            } catch (bytes memory reason) {
                // H-05: execution reverted — release the in-flight lock so this finalize can be
                // retried once the revert cause is fixed. (Reentrancy is impossible here: the
                // external call already returned control before this branch runs.)
                p.executed = false;
                emit ProposalExecutionFailed(id, winner, reason);
            }
        }
        emit Winner(id, winner, valid, didExecute, uint64(block.timestamp));
    }
}
