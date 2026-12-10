// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {VotingErrors} from "./VotingErrors.sol";
import {IMembershipAuthority} from "../interfaces/IMembershipAuthority.sol";

interface IBlockVotes {
    function clock() external view returns (uint48);
    function getPastVotes(address account, uint256 blockNumber) external view returns (uint256);
}

/// @notice Per-proposal policy lives outside the historical proposal arrays so their stride stays fixed.
library BallotPolicy {
    uint64 internal constant MAX_PAUSE = 2 days;

    bytes32 private constant SLOT = keccak256("poa.voting.binding.policy.v1");

    struct Snapshot {
        uint8 threshold; // zero is a legacy proposal
        uint32 quorum;
        uint64 voteBlock;
        bool binding;
        address executor;
        address authority;
        uint256 electorateVersion;
        uint64 executableAfter; // first executable timestamp, including when there is no review delay
        uint64 expiresAt; // zero means no expiry
    }

    struct Timing {
        uint32 minimumVoteMinutes;
        uint32 reviewDelaySeconds;
        uint32 executionWindowSeconds;
    }

    struct Layout {
        mapping(uint256 => Snapshot) snapshots;
        uint64 resumeAt;
        bool usedForBinding;
        Timing timing;
    }

    function layout() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") { s.slot := slot }
    }

    event BindingWindow(
        uint256 indexed id,
        uint256 rejectIndex,
        uint32 quorum,
        uint8 threshold,
        uint64 voteBlock,
        uint256 executableAfter,
        uint256 expiresAt
    );

    event BindingTimingSet(uint32 minimumVoteMinutes, uint32 reviewDelaySeconds, uint32 executionWindowSeconds);

    function setTiming(
        uint32 minimumVoteMinutes,
        uint32 reviewDelaySeconds,
        uint32 executionWindowSeconds,
        uint32 maxVoteMinutes
    ) internal {
        if (minimumVoteMinutes > maxVoteMinutes) {
            revert VotingErrors.DurationOutOfRange();
        }
        layout().timing = Timing(minimumVoteMinutes, reviewDelaySeconds, executionWindowSeconds);
        emit BindingTimingSet(minimumVoteMinutes, reviewDelaySeconds, executionWindowSeconds);
    }

    function timing()
        internal
        view
        returns (uint32 minimumVoteMinutes, uint32 reviewDelaySeconds, uint32 executionWindowSeconds)
    {
        Timing storage t = layout().timing;
        return (t.minimumVoteMinutes, t.reviewDelaySeconds, t.executionWindowSeconds);
    }

    function snapshot(
        uint256 id,
        uint8 threshold,
        uint32 quorum,
        address executor,
        address authority,
        bool binding,
        bool restricted,
        uint32 duration,
        uint256 options,
        uint256 lastBatchLength,
        uint64 end
    ) internal {
        Snapshot storage p = layout().snapshots[id];
        p.threshold = threshold;
        p.quorum = quorum;
        if (!binding) return;
        if (restricted || options < 2 || lastBatchLength != 0) revert VotingErrors.InvalidBindingBallot();
        Timing storage t = layout().timing;
        if (duration < t.minimumVoteMinutes) revert VotingErrors.DurationOutOfRange();
        // The organization sets quorum and support. The final no-action choice counts towards turnout.
        layout().usedForBinding = true;
        p.binding = true;
        p.voteBlock = uint64(block.number - 1);
        p.executor = executor;
        p.authority = authority;
        p.electorateVersion = IMembershipAuthority(authority).electorateVersion();
        // Voting is inclusive of end. No review delay means the first timestamp after voting closes.
        p.executableAfter = end + (t.reviewDelaySeconds == 0 ? uint64(1) : uint64(t.reviewDelaySeconds));
        if (t.executionWindowSeconds != 0) p.expiresAt = p.executableAfter + t.executionWindowSeconds;
        emit BindingWindow(id, options - 1, p.quorum, p.threshold, p.voteBlock, p.executableAfter, p.expiresAt);
    }

    function checkElectorate(Snapshot storage p, address executor, address authority) internal view {
        if (
            p.binding
                && (p.executor != executor
                    || p.authority != authority
                    || p.electorateVersion != IMembershipAuthority(authority).electorateVersion())
        ) {
            revert VotingErrors.ElectorateChanged();
        }
    }

    function checkExecution(Snapshot storage p) internal view {
        // No safe retroactive snapshot exists for pre-upgrade executable proposals.
        if (p.executableAfter == 0) revert VotingErrors.ReproposalRequired();
        if (block.timestamp < p.executableAfter) revert VotingErrors.ExecutionTooEarly();
        if (p.expiresAt != 0 && block.timestamp > p.expiresAt) revert VotingErrors.ExecutionExpired();
    }

    /// @notice Validate the resolved electorate while allowing unused fallback IDs to be staged.
    function checkSubjects(address account, uint256 bound, uint256[] memory fallbackIds) internal view {
        IMembershipAuthority authority = IMembershipAuthority(account);
        // The reserved zero ID identifies older authorities without an unknown-subject sentinel.
        bool explicitExistence = authority.electorateVersion(0) != 0;
        if (bound != 0) {
            _checkSubject(authority, bound, explicitExistence);
            return;
        }
        if (fallbackIds.length == 0) revert VotingErrors.InvalidBindingBallot();
        for (uint256 i; i < fallbackIds.length; ++i) {
            _checkSubject(authority, fallbackIds[i], explicitExistence);
        }
    }

    function _checkSubject(IMembershipAuthority authority, uint256 subject, bool explicitExistence) private view {
        if (subject == 0) revert VotingErrors.InvalidBindingBallot();
        bool exists =
            explicitExistence ? authority.getSubject(subject).exists : authority.electorateVersion(subject) != 0;
        if (!exists) revert VotingErrors.InvalidBindingBallot();
    }

    function checkAsset(address asset, uint64 voteBlock) internal view {
        if (IBlockVotes(asset).clock() != block.number) revert VotingErrors.InvalidVotingAsset();
        IBlockVotes(asset).getPastVotes(address(this), voteBlock);
    }

    /// @dev Legacy pauses can arm their recovery timer once; no caller can move it forward.
    function recoverPause() internal returns (bool) {
        Layout storage l = layout();
        if (l.resumeAt == 0) {
            l.resumeAt = uint64(block.timestamp) + MAX_PAUSE;
            return false;
        }
        if (block.timestamp < l.resumeAt) revert VotingErrors.RecoveryTooEarly();
        return true;
    }
}
