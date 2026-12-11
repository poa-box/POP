// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {VmSafe} from "forge-std/Vm.sol";
import {Test6Proposal40Check} from "./ReviewTest6Proposal40.s.sol";
import {console2} from "forge-std/console2.sol";
import {LibString} from "solady/utils/LibString.sol";
import {RehearseGovernorFleet} from "./RehearseGovernanceBlockers.s.sol";
import {RehearseSecuritySequence} from "./RehearseSecuritySequence.s.sol";
import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";

string constant SECURITY_PLAN = "script/config/protocol-security-candidates.json";
bytes32 constant SECURITY_PLAN_DIGEST = 0xbdc3f361b864761994f0fbd04d27d8e925d247b6db34f39faebbd47b05c3541a;

/// @dev The reviewed package contains all 25 CREATE3 deployments, including both voting implementations.
/// Activating the deployed components requires the separately authorized controller and migration calls.
abstract contract ReviewedProtocolSecurityStaging is SecurityCandidateStaging {
    error WrongReleaseChain(uint256 expected, uint256 actual);

    function _reviewedPlan(uint256 expectedChain) internal view returns (Entry[] memory) {
        if (block.chainid != expectedChain) revert WrongReleaseChain(expectedChain, block.chainid);
        return _plan(SECURITY_PLAN, SECURITY_PLAN_DIGEST);
    }
}

contract SimStageGnosis is ReviewedProtocolSecurityStaging {
    /// @notice Rehearse full-package staging on a Gnosis fork.
    function run() external returns (uint256 candidates) {
        return _simulateStaging(_reviewedPlan(100));
    }
}

contract SimStageArbitrum is ReviewedProtocolSecurityStaging {
    /// @notice Rehearse full-package staging on an Arbitrum One fork.
    function run() external returns (uint256 candidates) {
        return _simulateStaging(_reviewedPlan(42161));
    }
}

contract BroadcastStageGnosis is ReviewedProtocolSecurityStaging {
    /// @notice Stage the reviewed implementations and dependencies on Gnosis.
    function run() external {
        _recordStaging(_reviewedPlan(100));
    }
}

contract BroadcastStageArbitrum is ReviewedProtocolSecurityStaging {
    /// @notice Stage the reviewed implementations and dependencies on Arbitrum One.
    function run() external {
        _recordStaging(_reviewedPlan(42161));
    }
}

/// @dev Fork-only rehearsals. Cross-chain transport, Base and the production approval checks
/// are exercised separately by rehearse_protocol_release.py.
abstract contract ProtocolSecuritySimulation is ReviewedProtocolSecurityStaging {
    string private constant SNAPSHOTS = "script/config/protocol-security-fork-snapshots.json";
    bytes32 private constant SNAPSHOTS_HASH = 0xd1b64f0a4ca556e402a1862603fcac2aca8f69053befbae64ae072836d663100;

    // vm.parseJson encodes object keys in lexicographic order.
    struct Snapshot {
        bytes32 blockHash;
        uint256 blockNumber;
        uint256 chainId;
        uint256 evmHeight;
        bytes32[] orgIds;
        bytes32 reconciliation;
        uint256 shortfall;
        uint256 timestamp;
        address[] wallets;
    }

    error VotingCutoverBlocked(
        uint256 missingAuthorities,
        uint256 missingWitnesses,
        uint256 invalidElectorates,
        uint256 pendingProposals,
        uint256 activeDirectGovernors
    );

    function _selectSnapshot(uint256 chain) internal returns (Snapshot memory s) {
        require(vm.isContext(VmSafe.ForgeContext.ScriptDryRun), "use a fork without --broadcast");
        vm.activeFork();
        if (block.chainid != chain) revert WrongReleaseChain(chain, block.chainid);
        string memory data = vm.readFile(SNAPSHOTS);
        require(sha256(bytes(data)) == SNAPSHOTS_HASH, "unreviewed fork inventory");
        s = abi.decode(vm.parseJson(data, chain == 100 ? ".gnosis" : ".arbitrum"), (Snapshot));
        require(
            s.chainId == chain && block.timestamp == s.timestamp && block.number == s.evmHeight,
            "use the reviewed --fork-block-number"
        );

        // On Nitro the EVM height is the L1 block. Select the precise L2 state and compare
        // its RPC header with the independently reconciled hash before exercising any mutation.
        vm.rollFork(s.blockNumber);
        bytes memory byNumber = vm.rpc(
            "eth_getBlockByNumber", string.concat('["', LibString.toMinimalHexString(s.blockNumber), '",false]')
        );
        bytes memory byHash = vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(s.blockHash), '",false]'));
        require(byNumber.length > 32 && keccak256(byNumber) == keccak256(byHash), "fork header mismatch");
    }

    // Script helpers can exceed EIP-170. Etch helpers on the disposable fork so the actual
    // release deployments continue to enforce production code-size limits.
    function _scriptHelper(string memory artifact) internal returns (address helper) {
        helper = address(uint160(uint256(keccak256(abi.encode("poa.native.release.sim", artifact)))));
        require(helper.code.length == 0 && vm.getNonce(helper) == 0 && helper.balance == 0, "occupied script address");
        bytes memory code = vm.getDeployedCode(artifact);
        require(code.length > 0, "missing script runtime");
        vm.etch(helper, code);
        vm.allowCheatcodes(helper);
    }

    function _simulateProtocol(Snapshot memory s) internal {
        uint256 beforeVoting = vm.snapshotState();
        RehearseGovernorFleet.Counts memory c = RehearseGovernorFleet(
                _scriptHelper("RehearseGovernanceBlockers.s.sol:RehearseGovernorFleet")
            ).run(SECURITY_PLAN, SECURITY_PLAN_DIGEST);
        require(vm.revertToStateAndDelete(beforeVoting), "failed to restore fork after voting checks");

        (uint256 executors, uint256 wallets, uint256 topUp, address router) = RehearseSecuritySequence(
                _scriptHelper("RehearseSecuritySequence.s.sol:RehearseSecuritySequence")
            ).run(SECURITY_PLAN, SECURITY_PLAN_DIGEST, s.wallets, s.orgIds, s.reconciliation);
        require(
            executors > 0 && wallets == s.wallets.length && topUp == s.shortfall && router != address(0),
            "modeled sequence or reconciled inventory mismatch"
        );
        console2.log("Chain-local sequence exercised; see the complete rehearsal for release readiness");
        console2.log("Executor proxies verified", executors);
        console2.log("Wallets verified", wallets);
        console2.log("Modeled EntryPoint top-up in wei", topUp);
        console2.log("Modeled replacement AuthorityRouter", router);
        if (
            c.missingAuthority != 0 || c.missingWitnesses != 0 || c.invalidElectorates != 0 || c.pendingBinding != 0
                || c.directActive != 0
        ) {
            revert VotingCutoverBlocked(
                c.missingAuthority, c.missingWitnesses, c.invalidElectorates, c.pendingBinding, c.directActive
            );
        }
    }
}

contract SimGnosis is ProtocolSecuritySimulation {
    /// @notice Rehearse the chain-local Gnosis package and check the affected voting fleet.
    function run() external {
        _simulateProtocol(_selectSnapshot(100));
    }
}

contract SimArbitrum is ProtocolSecuritySimulation {
    /// @notice Rehearse the chain-local Arbitrum package and check the affected voting fleet.
    function run() external {
        _simulateProtocol(_selectSnapshot(42161));
    }
}

/// @notice Test the Gnosis upgrade sequence after the installed Test6 governor finalizes
/// its existing proposal 40, using its recorded votes on a disposable fork.
contract SimGnosisAfterProposal40 is ProtocolSecuritySimulation, Test6Proposal40Check {
    function run() external {
        Snapshot memory snapshot = _selectSnapshot(100);
        _checkTest6Proposal40();
        _simulateProtocol(snapshot);
    }
}
