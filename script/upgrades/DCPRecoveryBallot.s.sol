// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {DateTimeLib} from "solady/utils/DateTimeLib.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {DecentralParkRecovery} from "./DecentralParkRecovery.s.sol";

/// @notice Vote on reviewed DCP proposals and verify their Gnosis transaction results.
contract DCPRecoveryBallot is DecentralParkRecovery {
    error BallotUnavailable(string stage);
    error VotingWindowOpen(uint256 id, uint64 deadline);
    error VotingWindowClosed(uint256 id, uint64 deadline);
    error EarlierNonaffirmativeVote(uint256 id, address voter);
    error VoteUnverified(uint256 id, address voter);
    error ApprovalUnverified(uint256 id);
    error IncompleteBallotHistory(uint256 id);
    error WrongRecoveryStage(string stage);
    error ReadOnlyRehearsal();
    error UnconfirmedTransaction(address signer);

    HybridVoting internal constant DCP = HybridVoting(GOVERNOR);
    bytes32 private constant EXECUTED = keccak256("ProposalExecuted(uint256,uint256,uint256)");
    bytes32 private constant BATCH = keccak256("BatchExecuted(uint256,uint256)");
    bytes32 private constant WINNER = keccak256("Winner(uint256,uint256,bool,bool,uint64)");
    bytes32 private constant FAILED = keccak256("ProposalExecutionFailed(uint256,uint256,bytes)");
    bytes32 private constant VOTE = keccak256("VoteCast(uint256,address,uint8[],uint8[],uint256[],uint64)");

    enum Outcome {
        Pending,
        Approved,
        Defeated,
        Failed
    }

    struct History {
        Outcome outcome;
        bytes32 resultTx;
        uint256 votes;
        uint256 approvals;
        bool signerVoted;
        bool signerApproved;
    }

    /// @notice Approve a specific authenticated creation supplied by the optional receipt CLI.
    function approve(string memory stage, uint256 id, address signer, uint256 creationBlock) external {
        if (!matchesProposalAt(stage, id, creationBlock)) revert BallotUnavailable(stage);
        _castApproval(stage, id, signer);
    }

    /// @notice Finalize a specific authenticated creation supplied by the optional receipt CLI.
    function finalize(string memory stage, uint256 id, address signer, uint256 creationBlock) external {
        if (!matchesProposalAt(stage, id, creationBlock)) revert BallotUnavailable(stage);
        if (keccak256(bytes(stage)) == keccak256("restore")) _confirmInitial();
        _announceApproval(stage, id, signer);
    }

    /// @notice Check the current on-chain postconditions of one executed decision.
    function verifyResult(string memory stage) external view {
        _validateCustody();
        _checkResult(stage);
    }

    function _castApproval(string memory stage, uint256 id, address signer) internal {
        // A restoration opened under the previous policy keeps its original voting deadline.
        // Treasury creation and execution still require all three security decisions.
        if (keccak256(bytes(stage)) == keccak256("restore")) _checkExistingRestorationVote();
        else _checkStage(stage);
        uint64 deadline = DCP.proposalEndTimestamp(id);
        if (block.timestamp > deadline) revert VotingWindowClosed(id, deadline);
        uint8[] memory index = new uint8[](1);
        uint8[] memory weight = new uint8[](1);
        weight[0] = 100;
        vm.recordLogs();
        _startRecoverySigner(signer);
        DCP.vote(id, index, weight);
        _stopRecoverySigner();
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            VmSafe.Log memory entry = logs[i];
            if (
                entry.emitter == GOVERNOR && entry.topics.length == 3 && entry.topics[0] == VOTE
                    && uint256(entry.topics[1]) == id && address(uint160(uint256(entry.topics[2]))) == signer
                    && _approved(entry.data)
            ) return;
        }
        revert VoteUnverified(id, signer);
    }

    function _announceApproval(string memory stage, uint256 id, address signer) internal {
        uint64 deadline = DCP.proposalEndTimestamp(id);
        if (block.timestamp <= deadline) revert VotingWindowOpen(id, deadline);
        _checkStage(stage);
        uint256 count = _approvalActionCount(stage);
        vm.recordLogs();
        _startRecoverySigner(signer);
        (uint256 winner, bool valid) = DCP.announceWinner(id);
        _stopRecoverySigner();
        if (!valid || winner != 0) revert ApprovalUnverified(id);
        bool batchExecuted;
        bool proposalExecuted;
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            VmSafe.Log memory entry = logs[i];
            if (entry.topics.length < 2 || uint256(entry.topics[1]) != id || entry.data.length != 32) continue;
            if (abi.decode(entry.data, (uint256)) != count) continue;
            if (entry.emitter == DCP_EXECUTOR && entry.topics.length == 2 && entry.topics[0] == BATCH) {
                batchExecuted = true;
            }
            if (
                entry.emitter == GOVERNOR && entry.topics.length == 3 && entry.topics[0] == EXECUTED
                    && uint256(entry.topics[2]) == 0
            ) {
                proposalExecuted = true;
            }
        }
        if (!batchExecuted || !proposalExecuted) revert ApprovalUnverified(id);
        _checkResult(stage);
    }

    function _approved(bytes memory data) private pure returns (bool) {
        (uint8[] memory indexes, uint8[] memory weights,,) = abi.decode(data, (uint8[], uint8[], uint256[], uint64));
        uint256 allocation;
        for (uint256 i; i < indexes.length; ++i) {
            if (indexes[i] == 0) allocation += weights[i];
        }
        return allocation == 100;
    }

    function _approvalActionCount(string memory stage) internal pure returns (uint256) {
        bytes32 key = keccak256(bytes(stage));
        if (key == keccak256("remove")) return 4;
        if (key == keccak256("quorum")) return 1;
        if (key == keccak256("restore") || key == keccak256("proposers")) return 2;
        revert WrongRecoveryStage(stage);
    }

    function _history(string memory stage, uint256 id, uint256 created, address signer)
        internal
        returns (History memory h)
    {
        uint256 count = _approvalActionCount(stage);
        for (uint256 start = created; start <= block.number; start += 5000) {
            uint256 end = start + 4999 < block.number ? start + 4999 : block.number;
            Vm.EthGetLogs[] memory ballots = _logs(start, end, GOVERNOR, VOTE, id);
            for (uint256 i; i < ballots.length; ++i) {
                Vm.EthGetLogs memory entry = ballots[i];
                if (entry.removed) continue;
                bool fullApproval = _approved(entry.data);
                ++h.votes;
                if (fullApproval) ++h.approvals;
                if (address(uint160(uint256(entry.topics[2]))) == signer) {
                    h.signerVoted = true;
                    h.signerApproved = fullApproval;
                }
            }
            Vm.EthGetLogs[] memory winners = _logs(start, end, GOVERNOR, WINNER, id);
            for (uint256 i; i < winners.length; ++i) {
                Vm.EthGetLogs memory entry = winners[i];
                if (entry.removed) continue;
                (bool valid, bool executed,) = abi.decode(entry.data, (bool, bool, uint64));
                h.resultTx = entry.transactionHash;
                if (valid && entry.topics[2] == bytes32(0)) {
                    if (
                        executed && _receiptEvent(entry, DCP_EXECUTOR, BATCH, id, count)
                            && _receiptEvent(entry, GOVERNOR, EXECUTED, id, count)
                    ) {
                        h.outcome = Outcome.Approved;
                    } else if (!executed && _receiptEvent(entry, GOVERNOR, FAILED, id, count)) {
                        h.outcome = Outcome.Failed;
                    } else {
                        revert ApprovalUnverified(id);
                    }
                } else {
                    h.outcome = Outcome.Defeated;
                }
            }
        }
        // The installed v14 governor has no public getter for these packed Proposal fields.
        // Its ten-slot Proposal ends with bool executed, then uint32 voterCount.
        uint256 proposalsSlot = uint256(keccak256("poa.hybridvoting.v2.storage")) + 6;
        uint256 lastSlot = uint256(keccak256(abi.encode(proposalsSlot))) + 10 * id + 9;
        uint256 stored = uint256(vm.load(GOVERNOR, bytes32(lastSlot)));
        bool finalized = uint8(stored) != 0;
        bool terminal = h.outcome == Outcome.Approved || h.outcome == Outcome.Defeated;
        if (uint32(stored >> 8) != h.votes || finalized != terminal) revert IncompleteBallotHistory(id);
    }

    function _logs(uint256 first, uint256 last, address emitter, bytes32 signature, uint256 id)
        private
        returns (Vm.EthGetLogs[] memory)
    {
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = signature;
        topics[1] = bytes32(id);
        return vm.eth_getLogs(first, last, emitter, topics);
    }

    function _receiptEvent(Vm.EthGetLogs memory winner, address emitter, bytes32 signature, uint256 id, uint256 count)
        private
        returns (bool)
    {
        Vm.EthGetLogs[] memory entries = _logs(winner.blockNumber, winner.blockNumber, emitter, signature, id);
        for (uint256 i; i < entries.length; ++i) {
            Vm.EthGetLogs memory entry = entries[i];
            if (entry.removed || entry.blockHash != winner.blockHash || entry.transactionHash != winner.transactionHash)
            {
                continue;
            }
            if (signature == BATCH && entry.topics.length != 2) continue;
            if (signature != BATCH && (entry.topics.length != 3 || entry.topics[2] != bytes32(0))) continue;
            if (signature == FAILED || (entry.data.length == 32 && abi.decode(entry.data, (uint256)) == count)) {
                return true;
            }
        }
        return false;
    }

    function _confirmInitial() internal {
        _confirmed("remove");
        _confirmed("proposers");
        _confirmed("quorum");
    }

    function _confirmed(string memory stage) private {
        (uint256 id, History memory h) = _load(stage, address(0));
        if (h.outcome != Outcome.Approved) revert ApprovalUnverified(id);
        _checkResult(stage);
    }

    function _load(string memory stage, address signer) internal returns (uint256 id, History memory h) {
        (bool found, uint256 minedId, uint256 created) = _findReviewed(stage);
        if (!found) revert BallotUnavailable(stage);
        id = minedId;
        h = _history(stage, id, created, signer);
    }
}

/// @notice Gnosis operator entry points. Each call discovers already-mined proposal IDs before using them.
contract BroadcastDCPRecovery is DCPRecoveryBallot {
    /// @notice Open any missing initial security ballots in independent Gnosis transactions.
    function open() external {
        (bool removal,,) = _findReviewed("remove");
        (bool proposers,,) = _findReviewed("proposers");
        (bool quorum,,) = _findReviewed("quorum");
        if (!removal || !proposers || !quorum) _requireNoPending(PROPOSER);
        if (!removal) _submit("remove");
        if (!proposers) _submit("proposers");
        if (!quorum) _submit("quorum");
    }

    /// @notice Vote 100% to approve each mined initial proposal using the configured signer.
    function approveInitial() external {
        _voteOn("remove");
        _voteOn("proposers");
        _voteOn("quorum");
    }

    /// @notice Vote 100% to approve one mined proposal from DCP_SIGNER (default: the proposer).
    function approve(string memory stage) external {
        _voteOn(stage);
    }

    /// @notice Finalize the initial proposals after their deadlines, applying the proposer policy before quorum.
    function settleInitial() external {
        _settle("remove");
        _settle("proposers");
        _settle("quorum");
    }

    /// @notice Finalize an independent proposal if another needs separate attention.
    function settle(string memory stage) external {
        _settle(stage);
    }

    /// @notice Open treasury restoration only after proving all three initial receipts and current postconditions.
    function openRestoration() external {
        (bool found,,) = _findReviewed("restore");
        if (!found) {
            _confirmInitial();
            _requireNoPending(PROPOSER);
            _submit("restore");
        }
    }

    /// @notice Execute approval of both treasury repairs after the restoration deadline.
    function finish() external {
        _settle("restore");
    }

    /// @notice Print authenticated IDs, UTC deadlines, affirmative votes, receipts and current postconditions.
    function status() external {
        _status("remove");
        _status("proposers");
        _status("quorum");
        _status("restore");
    }

    function _voteOn(string memory stage) private {
        (uint256 id, History memory h) = _load(stage, _signer());
        if (h.outcome == Outcome.Approved) {
            _checkResult(stage);
            return;
        }
        address signer = _signer();
        if (h.outcome != Outcome.Pending) revert ApprovalUnverified(id);
        if (h.signerVoted) {
            if (!h.signerApproved) revert EarlierNonaffirmativeVote(id, signer);
            return;
        }
        _requireNoPending(signer);
        _castApproval(stage, id, signer);
    }

    function _settle(string memory stage) private {
        (uint256 id, History memory h) = _load(stage, _signer());
        if (h.outcome == Outcome.Approved) {
            _checkResult(stage);
            return;
        }
        if (h.outcome == Outcome.Defeated) revert ApprovalUnverified(id);
        if (keccak256(bytes(stage)) == keccak256("restore")) _confirmInitial();
        address signer = _signer();
        _requireNoPending(signer);
        _announceApproval(stage, id, signer);
    }

    function _status(string memory stage) private {
        (bool found, uint256 id, uint256 created) = _findReviewed(stage);
        console2.log(stage);
        if (!found) {
            console2.log("No mined proposal from the reviewed signer");
            return;
        }
        console2.log("Mined DCP proposal ID", id);
        uint64 deadline = DCP.proposalEndTimestamp(id);
        (uint256 year, uint256 month, uint256 day, uint256 hour, uint256 minute, uint256 second) =
            DateTimeLib.timestampToDateTime(deadline);
        console2.log(
            "Voting deadline (UTC)",
            string.concat(
                vm.toString(year),
                "-",
                _two(month),
                "-",
                _two(day),
                " ",
                _two(hour),
                ":",
                _two(minute),
                ":",
                _two(second)
            )
        );
        History memory h = _history(stage, id, created, _signer());
        console2.log("Total voting wallets", h.votes);
        console2.log("Full approval votes", h.approvals);
        if (h.outcome == Outcome.Pending) {
            console2.log(
                block.timestamp <= DCP.proposalEndTimestamp(id)
                    ? "Voting open"
                    : "Voting closed. Awaiting finalization."
            );
        } else {
            console2.logBytes32(h.resultTx);
            if (h.outcome == Outcome.Approved) {
                _checkResult(stage);
                console2.log("Approved batch executed. Current on-chain state verified.");
            } else {
                console2.log(h.outcome == Outcome.Defeated ? "Closed without approval" : "Execution failed");
            }
        }
    }

    function _two(uint256 value) private pure returns (string memory) {
        return value < 10 ? string.concat("0", vm.toString(value)) : vm.toString(value);
    }

    function _signer() private view returns (address) {
        return vm.envOr("DCP_SIGNER", PROPOSER);
    }

    function _requireNoPending(address signer) private {
        string memory parameters = string.concat('["', vm.toString(signer), '","');
        bytes memory confirmed = vm.rpc("eth_getTransactionCount", string.concat(parameters, 'latest"]'));
        bytes memory pending = vm.rpc("eth_getTransactionCount", string.concat(parameters, 'pending"]'));
        if (keccak256(confirmed) != keccak256(pending)) revert UnconfirmedTransaction(signer);
    }
}

/// @notice Exercise the same creation, vote and finalization calls on a fresh disposable DCP fork.
contract SimDCPRecovery is DCPRecoveryBallot {
    address private constant SECOND_VOTER = 0x442Fc400c23d5eb3B904E07e340117Bb7F5441FB;

    /// @notice Rehearse the recovery ballots through their on-chain deadlines using two reviewed eligible signers.
    function run() external {
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) revert ReadOnlyRehearsal();
        _validateCustody();
        uint256 removeId = DCP.proposalsCount();
        _submit("remove");
        uint256 proposersId = DCP.proposalsCount();
        _submit("proposers");
        uint256 quorumId = DCP.proposalsCount();
        _submit("quorum");
        _castApproval("remove", removeId, PROPOSER);
        _castApproval("proposers", proposersId, PROPOSER);
        _castApproval("quorum", quorumId, PROPOSER);
        _castApproval("remove", removeId, SECOND_VOTER);
        _castApproval("proposers", proposersId, SECOND_VOTER);
        _castApproval("quorum", quorumId, SECOND_VOTER);
        vm.warp(DCP.proposalEndTimestamp(quorumId) + 1);
        _announceApproval("remove", removeId, PROPOSER);
        _announceApproval("proposers", proposersId, PROPOSER);
        _announceApproval("quorum", quorumId, PROPOSER);
        uint256 restoreId = DCP.proposalsCount();
        _submit("restore");
        _castApproval("restore", restoreId, PROPOSER);
        _castApproval("restore", restoreId, SECOND_VOTER);
        vm.warp(DCP.proposalEndTimestamp(restoreId) + 1);
        _announceApproval("restore", restoreId, PROPOSER);
        console2.log("PASS - DCP removal, proposer restrictions, quorum two and restoration of both treasuries");
    }

    function _startRecoverySigner(address signer) internal override {
        vm.startPrank(signer);
    }

    function _stopRecoverySigner() internal override {
        vm.stopPrank();
    }
}
