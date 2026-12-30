// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "forge-std/console.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";
import {ProtocolTimelock} from "../../src/ProtocolTimelock.sol";
import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";
import {ReviewedRelease} from "../helpers/ReviewedRelease.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManager} from "../../src/PoaManager.sol";

/**
 * @title CrossChainUpgrade
 * @notice Multi-step script for executing cross-chain beacon upgrades.
 *
 * Workflow:
 *   1. Deploy the new implementation to all chains via DeterministicDeployer
 *   2. Trigger the upgrade on the home chain (auto-propagates to satellites)
 *   3. Verify all chains have the new implementation
 *
 * Usage:
 *   # Step 1: Deploy impl to all chains
 *   DETERMINISTIC_DEPLOYER=0x... CREATION_CODE_FILE=out/HybridVoting.sol/HybridVoting.json \
 *   forge script script/CrossChainUpgrade.s.sol:DeployImplAllChains \
 *     --sig "run(string,string)" "HybridVoting" "v3" \
 *     --rpc-url $RPC_URL --broadcast
 *
 *   # Step 2: Trigger upgrade on home chain
 *   HUB=0x... DETERMINISTIC_DEPLOYER=0x... \
 *   forge script script/CrossChainUpgrade.s.sol:TriggerUpgrade \
 *     --sig "run(string,string)" "HybridVoting" "v3" \
 *     --rpc-url $HOME_RPC_URL --broadcast
 *
 *   # Step 3: Verify (read-only)
 *   POAMANAGER=0x... \
 *   forge script script/CrossChainUpgrade.s.sol:VerifyUpgrade \
 *     --sig "run(string)" "HybridVoting" \
 *     --rpc-url $RPC_URL
 */

/// @notice Deploy a new implementation to a chain via DeterministicDeployer.
///         Run this on each target chain (or use --multi for parallel deployment).
contract DeployImplAllChains is Script {
    function run(string calldata typeName, string calldata version) public {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address ddAddr = vm.envAddress("DETERMINISTIC_DEPLOYER");

        // Read creation code from environment (hex-encoded bytecode)
        bytes memory creationCode = vm.envBytes("CREATION_CODE");

        console.log("\n=== Deploying Implementation ===");
        console.log("Type:", typeName);
        console.log("Version:", version);

        vm.startBroadcast(deployerKey);

        DeterministicDeployer dd = DeterministicDeployer(ddAddr);
        bytes32 salt = dd.computeSalt(typeName, version);
        address predicted = dd.computeAddress(salt);

        if (predicted.code.length > 0) {
            console.log("Already deployed at:", predicted);
        } else {
            address deployed = dd.deploy(salt, creationCode);
            console.log("Deployed at:", deployed);
        }

        vm.stopBroadcast();
    }
}

/// @notice Trigger a cross-chain upgrade from the home chain Hub.
///         The signer funds the destination fees in the reviewed release manifest.
contract TriggerUpgrade is Script {
    function run(string calldata typeName, string calldata version) public {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address hubAddr = vm.envAddress("HUB");
        address ddAddr = vm.envAddress("DETERMINISTIC_DEPLOYER");

        DeterministicDeployer dd = DeterministicDeployer(ddAddr);
        bytes32 salt = dd.computeSalt(typeName, version);
        address newImpl = dd.computeAddress(salt);

        console.log("\n=== Triggering Cross-Chain Upgrade ===");
        console.log("Type:", typeName);
        console.log("Version:", version);
        console.log("New impl:", newImpl);
        console.log("Hub:", hubAddr);

        require(newImpl.code.length > 0, "Implementation not deployed on this chain");

        vm.startBroadcast(deployerKey);

        ReviewedRelease.upgrade(PoaManagerHub(payable(hubAddr)), typeName, newImpl, version);

        vm.stopBroadcast();

        console.log("Upgrade triggered. Hyperlane will relay to satellites.");
    }
}

/// @notice Read-only verification that a beacon points to the expected implementation.
contract VerifyUpgrade is Script {
    function run(string calldata typeName) public view {
        address pmAddr = vm.envAddress("POAMANAGER");

        PoaManager pm = PoaManager(pmAddr);
        bytes32 typeId = keccak256(bytes(typeName));
        address currentImpl = pm.getCurrentImplementationById(typeId);

        console.log("\n=== Upgrade Verification ===");
        console.log("Type:", typeName);
        console.log("PoaManager:", pmAddr);
        console.log("Current implementation:", currentImpl);
        require(
            currentImpl == vm.envAddress("EXPECTED_IMPLEMENTATION") && currentImpl.code.length > 0
                && currentImpl.codehash == vm.envBytes32("EXPECTED_RUNTIME_HASH"),
            "Release identity mismatch"
        );
    }
}

/// @notice Produce the two calls needed after a ProtocolTimelock owns the Hub. Place the first
/// call in a governance proposal, then send the second to the timelock with the listed value
/// after its delay. The salt, manifest and destination fees are committed by the proposal.
contract PrepareReviewedRelease is Script {
    function run()
        public
        view
        returns (address controller, bytes memory scheduleCall, bytes memory executeCall, uint256 value)
    {
        RemoteCommand.Release memory release = abi.decode(vm.envBytes("REVIEWED_RELEASE"), (RemoteCommand.Release));
        require(release.chainId == block.chainid && release.hub.code.length > 0, "Wrong release chain");
        value = ReviewedRelease.totalFee(release);
        PoaManagerHub hub = PoaManagerHub(payable(release.hub));
        (controller, scheduleCall, executeCall) =
            ReviewedRelease.preparation(hub, abi.encodeCall(hub.executeReviewed, (release)), release.validUntil, value);
    }
}

/// @notice Produce governance and public timelock calls for a destination-only repair.
contract PrepareReviewedRepair is Script {
    function run()
        public
        view
        returns (address controller, bytes memory scheduleCall, bytes memory executeCall, uint256 value)
    {
        PoaManagerHub hub = PoaManagerHub(payable(vm.envAddress("HUB")));
        (RemoteCommand.Destination memory destination, uint64 validUntil) =
            abi.decode(vm.envBytes("REVIEWED_REPAIR"), (RemoteCommand.Destination, uint64));
        value = destination.fee;
        (controller, scheduleCall, executeCall) = ReviewedRelease.preparation(
            hub, abi.encodeCall(hub.dispatchReviewed, (destination, validUntil)), validUntil, value
        );
    }
}

/// @notice Produce the checked governance schedule and execution calls for an explicitly
/// reviewed expired-command skip. The exact old envelope digest is verified on the Hub.
contract PrepareExpiredSkip is Script {
    function run()
        public
        view
        returns (address controller, bytes memory scheduleCall, bytes memory executeCall, uint256 value)
    {
        PoaManagerHub hub = PoaManagerHub(payable(vm.envAddress("HUB")));
        (uint256 index, RemoteCommand.Envelope memory original) =
            abi.decode(vm.envBytes("EXPIRED_ENVELOPE"), (uint256, RemoteCommand.Envelope));
        require(block.timestamp > original.validUntil, "Command still valid");
        value = vm.envUint("SKIP_DISPATCH_FEE");
        (controller, scheduleCall, executeCall) = ReviewedRelease.preparation(
            hub, abi.encodeCall(hub.skipExpired, (index, original)), type(uint64).max, value
        );
    }
}
