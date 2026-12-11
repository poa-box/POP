// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {VotingErrors} from "../../src/libs/VotingErrors.sol";
import {ZkEmailInvites} from "../../src/ZkEmailInvites.sol";

abstract contract Test6Proposal40Check is Script {
    HybridVoting internal constant GOVERNOR = HybridVoting(0xF642DdE77848dC195c8089F4042A311Ed650d7a6);
    address private constant EXECUTOR = 0xA09F1035Ff97d17ccA40048F027c654b66B83183;
    ZkEmailInvites private constant INVITES = ZkEmailInvites(0xADAf24f05EE0D647A7c2AF5cAD0F377F1B159FD2);
    uint256 internal constant ID = 40;
    // The full historical review observed this proposal still pending at this exact Gnosis block.
    uint256 private constant PENDING_BLOCK = 49_720_697;
    bytes32 private constant OLD_ROOT = 0x1d5d75df3ee05a0a90c42f0fe423f3c063dedf3466378e45a8343bfef18ebc46;
    bytes32 private constant OLD_CID = 0xfa9890131361a43e1b25f76ed252a5a7c533a9c9bc1e3302fa45aa7a31560842;
    bytes32 private constant ROOT = 0xf93f7205f06f367f030d363b75df50f621e9fbef09012c29ec2c2c3e58ab7685;
    bytes32 private constant CID = 0x7ec9103a271e09a63d64fe6ecc1fb6e2be0a145d7c71a9287a945f364b540079;
    bytes32 private constant EXECUTED = keccak256("ProposalExecuted(uint256,uint256,uint256)");

    function _checkTest6Creation() internal {
        require(block.chainid == 100 && block.number >= PENDING_BLOCK, "use a current Gnosis fork");
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)");
        VmSafe.EthGetLogs[] memory creation = vm.eth_getLogs(47_504_543, 47_504_543, address(GOVERNOR), topics);
        require(
            creation.length == 1 && !creation[0].removed
                && creation[0].blockHash == 0xcc3229af0ca830ce1fae77a46c05b7c49b9c30abb7e47e8615c15f9f36fff7e6
                && creation[0].transactionHash == 0x77a7fc480ce3f0ec154c12b93d1c85f8b055b7804134aa2ab22d50aa51ea77ff
                && abi.decode(creation[0].data, (uint256)) == ID,
            "unrecognized Test6 proposal creation"
        );
    }

    /// @dev Called on a fork with the reviewed v15 installed. Reverting rolls back the attempted finalization.
    function _requireTest6Reproposal() internal {
        (bool ok, bytes memory reason) = address(GOVERNOR).call(abi.encodeCall(GOVERNOR.announceWinner, (ID)));
        require(
            !ok && reason.length == 4 && bytes4(reason) == VotingErrors.ReproposalRequired.selector,
            "Test6 proposal 40 did not require a new proposal"
        );
    }

    function _requireOriginalAllowlist() internal view {
        require(INVITES.merkleRoot() == OLD_ROOT && INVITES.allowlistCid() == OLD_CID, "review changed Test6 allowlist");
    }

    function _checkTest6Proposal40() internal {
        require(vm.isContext(VmSafe.ForgeContext.ScriptDryRun), "read-only fork review; omit --broadcast");
        vm.activeFork();
        _checkTest6Creation();
        console2.log("Test6 HybridVoting governor", address(GOVERNOR));
        console2.log("Test6 proposal", ID);
        console2.log("Voting deadline UTC (Unix seconds)", GOVERNOR.proposalEndTimestamp(ID));
        console2.log("Test6 Executor", EXECUTOR);
        console2.log("Single zero-value call to ZkEmailInvites.setActiveAllowlist(bytes32,bytes32)", address(INVITES));
        bytes memory writeData = abi.encodeCall(INVITES.setActiveAllowlist, (ROOT, CID));
        console2.logBytes(writeData);
        console2.log("Current Merkle root and allowlist CID digest");
        console2.logBytes32(INVITES.merkleRoot());
        console2.logBytes32(INVITES.allowlistCid());
        console2.log("Approved Merkle root and allowlist CID digest");
        console2.logBytes32(ROOT);
        console2.logBytes32(CID);
        bytes32[] memory topics = new bytes32[](3);
        topics[0] = EXECUTED;
        topics[1] = bytes32(ID);
        // Topic 2 is the winning option, zero. Limit RPC requests to bounded ranges.
        for (uint256 start = PENDING_BLOCK; start <= block.number; start += 8192) {
            uint256 end = start + 8191;
            VmSafe.EthGetLogs[] memory records =
                vm.eth_getLogs(start, end > block.number ? block.number : end, address(GOVERNOR), topics);
            if (records.length == 0) continue;
            require(
                records.length == 1 && !records[0].removed && _singleCall(records[0].data), "unexpected Test6 execution"
            );
            _verifyMined(records[0]);
            return;
        }
        require(
            GOVERNOR.executor() == EXECUTOR && Executor(payable(EXECUTOR)).allowedCaller() == address(GOVERNOR),
            "Test6 governor or Executor changed"
        );
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
        IBeacon beacon = IBeacon(address(uint160(uint256(vm.load(address(GOVERNOR), slot)))));
        address implementation = beacon.implementation();
        if (implementation == 0x0775A959Ae12df7F3AfCe15EbA7562165f13A695) {
            _requireTest6Reproposal();
            console2.log("Test6 proposal 40 remains unexecuted. The installed v15 governor requires a new proposal.");
            console2.log(
                "Original allowlist still active", INVITES.merkleRoot() == OLD_ROOT && INVITES.allowlistCid() == OLD_CID
            );
            return;
        }
        require(implementation == 0x4c679183EF00d0a3DA41aEf789b320e687bdeA1A, "review Test6 governor version");
        _requireOriginalAllowlist();
        IExecutor.Call[] memory batch = new IExecutor.Call[](1);
        batch[0] = IExecutor.Call(address(INVITES), 0, writeData);
        vm.expectCall(EXECUTOR, 0, abi.encodeCall(IExecutor.execute, (ID, batch)), 1);
        vm.expectCall(address(INVITES), 0, writeData, 1);
        vm.recordLogs();
        (uint256 winner, bool valid) = GOVERNOR.announceWinner(ID);
        require(valid && winner == 0, "Test6 affirmative option did not pass");
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(GOVERNOR) && logs[i].topics.length == 3 && logs[i].topics[0] == EXECUTED
                    && logs[i].topics[1] == bytes32(ID) && logs[i].topics[2] == 0 && _singleCall(logs[i].data)
            ) {
                require(INVITES.merkleRoot() == ROOT && INVITES.allowlistCid() == CID, "Test6 action failed");
                console2.log("Pending on chain. Fork finalization replaced Test6's active email-join allowlist.");
                return;
            }
        }
        revert("missing Test6 execution receipt on fork");
    }

    function _singleCall(bytes memory data) private pure returns (bool) {
        return data.length == 32 && abi.decode(data, (uint256)) == 1;
    }

    function _verifyMined(VmSafe.EthGetLogs memory receipt) private {
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = keccak256("BatchExecuted(uint256,uint256)");
        topics[1] = bytes32(ID);
        VmSafe.EthGetLogs[] memory logs = vm.eth_getLogs(receipt.blockNumber, receipt.blockNumber, EXECUTOR, topics);
        require(
            logs.length == 1 && !logs[0].removed && logs[0].transactionHash == receipt.transactionHash
                && _singleCall(logs[0].data),
            "missing matching Test6 Executor receipt"
        );
        topics = new bytes32[](3);
        topics[0] = keccak256("ActiveAllowlistSet(bytes32,bytes32)");
        topics[1] = ROOT;
        topics[2] = CID;
        logs = vm.eth_getLogs(receipt.blockNumber, receipt.blockNumber, address(INVITES), topics);
        for (uint256 i; i < logs.length; ++i) {
            if (!logs[i].removed && logs[i].transactionHash == receipt.transactionHash) {
                console2.log("Already finalized. Verified the on-chain Test6 allowlist rotation transaction:");
                console2.logBytes32(receipt.transactionHash);
                console2.log(
                    "Approved allowlist is still current", INVITES.merkleRoot() == ROOT && INVITES.allowlistCid() == CID
                );
                return;
            }
        }
        revert("missing approved allowlist update in Test6 transaction");
    }
}

/// @notice Review Test6's recorded vote and its effect, without a key, on a Gnosis fork.
contract ReviewTest6Proposal40 is Test6Proposal40Check {
    function run() external {
        _checkTest6Proposal40();
    }
}
