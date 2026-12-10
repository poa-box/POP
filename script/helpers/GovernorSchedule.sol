// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {HybridVoting} from "../../src/HybridVoting.sol";
import {BallotPolicy} from "../../src/libs/BallotPolicy.sol";

/// @dev Script reads for Hybrid ballots across the v14-to-v15 upgrade.
library GovernorSchedule {
    function voteMinutes(address governor, uint32 preferred) internal view returns (uint32) {
        try HybridVoting(governor).bindingTiming() returns (uint32 minimum, uint32, uint32) {
            return minimum > preferred ? minimum : preferred;
        } catch (bytes memory reason) {
            _requireLegacySelector(reason);
            return preferred;
        }
    }

    function executionWindow(address governor, uint256 id) internal view returns (uint256 earliest, uint256 expiry) {
        uint256 end = HybridVoting(governor).proposalEndTimestamp(id);
        try HybridVoting(governor).proposalPolicy(id) returns (BallotPolicy.Snapshot memory policy) {
            require(policy.binding && policy.executableAfter > end, "ballot has no executable timing snapshot");
            return (policy.executableAfter, policy.expiresAt);
        } catch (bytes memory reason) {
            _requireLegacySelector(reason);
            return (end + 1, 0);
        }
    }

    // v14 reverts with empty data for an unknown selector. Propagate governor errors.
    function _requireLegacySelector(bytes memory reason) private pure {
        if (reason.length != 0) {
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
    }
}

/// @notice Read the first executable timestamp and optional expiry of an existing binding ballot.
contract ReadGovernorSchedule {
    function voteMinutes(address governor, uint32 preferred) external view returns (uint32 duration) {
        return GovernorSchedule.voteMinutes(governor, preferred);
    }

    function run(address governor, uint256 id) external view returns (uint256 earliest, uint256 expiry) {
        return GovernorSchedule.executionWindow(governor, id);
    }
}
