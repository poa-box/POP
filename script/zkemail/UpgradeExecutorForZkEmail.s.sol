// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.21;

import "forge-std/Script.sol";
import "forge-std/console.sol";

import {Executor} from "../../src/Executor.sol";
import {ReviewedRelease} from "../helpers/ReviewedRelease.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";

/*
 * ============================================================================
 * Upgrade the Executor beacon for ZK Email — CROSS-CHAIN  —  SECURITY-CRITICAL
 * ============================================================================
 *
 * Historical rollout purpose: allow organizations to authorize a ZkEmailInvites minter by vote.
 * The current Executor also supports delayed caller rotation, pause recovery and checked calls.
 * Build and review the complete current implementation and storage layout for each chain.
 * The historical version label and deterministic address alone cannot identify the current runtime.
 *
 * The released implementation is staged through DeterministicDeployer. The Hub accepts a
 * reviewed per-chain manifest, including the predecessor, candidate runtime and destination fees.
 * After custody handoff the corresponding target-timelock operation must have matured.
 *
 * The upgrade affects organizations that mirror the protocol Executor beacon. Verify the
 * Gnosis beacon and Test6 mirror after delivery. A historical CREATE3 slot occupied by a
 * different implementation requires a separately reviewed version and a fresh salt.
 *
 * Usage:
 *   FOUNDRY_PROFILE=production forge script \
 *     script/zkemail/UpgradeExecutorForZkEmail.s.sol:SimUpgradeExecutorArbitrum --fork-url arbitrum -vvv
 *
 *   source .env && FOUNDRY_PROFILE=production forge script \
 *     script/zkemail/UpgradeExecutorForZkEmail.s.sol:Step1_DeployExecutorOnGnosis --rpc-url gnosis --broadcast --slow
 *   source .env && FOUNDRY_PROFILE=production forge script \
 *     script/zkemail/UpgradeExecutorForZkEmail.s.sol:Step2_UpgradeExecutorFromArbitrum --rpc-url arbitrum --broadcast --slow
 *   forge script script/zkemail/UpgradeExecutorForZkEmail.s.sol:Step3_VerifyExecutorGnosis --rpc-url gnosis
 * ============================================================================
 */

interface IPoaManagerViewExec {
    function getCurrentImplementationById(bytes32 typeId) external view returns (address);
}

interface IBeaconImpl {
    function implementation() external view returns (address);
}

abstract contract UpgradeExecutorBase is Script {
    address internal constant HUDSON = 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9;
    address internal constant DD = 0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a;

    address internal constant ARB_HUB = 0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71;
    address internal constant ARB_POA_MANAGER = 0xFF585Fae4A944cD173B19158C6FC5E08980b0815;
    address internal constant GNOSIS_POA_MANAGER = 0x794fD39e75140ee1545B1B022E5486B7c863789b;
    // Test6 executor (Mirror-mode beacon proxy) — proves the upgrade reaches an existing org (Gnosis).
    address internal constant TEST6_EXECUTOR = 0xA09F1035Ff97d17ccA40048F027c654b66B83183;

    string internal constant VERSION = "v-zkemail-1";
    bytes32 internal constant EXECUTOR_ID = keccak256("Executor");
    // ERC-1967 beacon slot: keccak256("eip1967.proxy.beacon") - 1
    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

    function _beaconOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, BEACON_SLOT))));
    }

    function _broadcastKey() internal view returns (uint256) {
        return vm.envUint(vm.envExists("PRIVATE_KEY") ? "PRIVATE_KEY" : "DEPLOYER_PRIVATE_KEY");
    }

    function _checkExecutorRuntime(address implementation) internal view {
        require(implementation.codehash == keccak256(type(Executor).runtimeCode), "Unexpected Executor runtime");
    }

    function _ddDeployExecutor() internal returns (address addr) {
        DeterministicDeployer dd = DeterministicDeployer(DD);
        bytes32 salt = dd.computeSalt("Executor", VERSION);
        addr = dd.computeAddress(salt);
        if (addr.code.length == 0) {
            address deployed = dd.deploy(salt, type(Executor).creationCode);
            require(deployed == addr, "DD address mismatch");
        }
        _checkExecutorRuntime(addr);
    }
}

contract Step1_DeployExecutorOnGnosis is UpgradeExecutorBase {
    function run() public {
        console.log("\n=== Step 1: DD-deploy the Executor impl on Gnosis ===");
        vm.startBroadcast(_broadcastKey());
        address impl = _ddDeployExecutor();
        vm.stopBroadcast();
        require(impl.code.length > 0, "impl has no code");
        console.log("  Executor impl:", impl);
        console.log("\nNext: Step2_UpgradeExecutorFromArbitrum");
    }
}

contract Step2_UpgradeExecutorFromArbitrum is UpgradeExecutorBase {
    function run() public {
        PoaManagerHub hub = PoaManagerHub(payable(ARB_HUB));
        // The checked release executes through the owning timelock after handoff.
        require(!hub.paused(), "Hub is paused");

        console.log("\n=== Step 2: deploy Executor impl on Arbitrum + upgrade beacon cross-chain ===");
        vm.startBroadcast(_broadcastKey());
        address impl = _ddDeployExecutor();
        vm.stopBroadcast();
        // This local script call separates staging from submission. It never enters the broadcast queue.
        this.submitReviewedRelease(impl);

        require(
            IPoaManagerViewExec(ARB_POA_MANAGER).getCurrentImplementationById(EXECUTOR_ID) == impl,
            "arb: Executor beacon not upgraded"
        );
        console.log("  Executor impl:", impl);
        console.log("Arbitrum Executor upgrade: PASS. Wait ~5 min for relay, then Step3_VerifyExecutorGnosis.");
    }

    function submitReviewedRelease(address implementation) external {
        require(msg.sender == address(this), "Script orchestration only");
        vm.startBroadcast(_broadcastKey());
        ReviewedRelease.upgrade(PoaManagerHub(payable(ARB_HUB)), "Executor", implementation, VERSION);
        vm.stopBroadcast();
    }
}

contract Step3_VerifyExecutorGnosis is UpgradeExecutorBase {
    function run() public view {
        DeterministicDeployer dd = DeterministicDeployer(DD);
        address impl = dd.computeAddress(dd.computeSalt("Executor", VERSION));

        _checkExecutorRuntime(impl);
        require(
            IPoaManagerViewExec(GNOSIS_POA_MANAGER).getCurrentImplementationById(EXECUTOR_ID) == impl,
            "Gnosis Executor beacon mismatch"
        );
        require(IBeaconImpl(_beaconOf(TEST6_EXECUTOR)).implementation() == impl, "Test6 Executor beacon mismatch");
        console.log("Verified the compiled Executor runtime and both Gnosis beacon pointers:", impl);
    }
}

/// @notice Fork-sim on Arbitrum: stage the Executor and submit its reviewed Hub release, then
///         assert the Arbitrum-local beacon switched. Gnosis relay + Test6 mirror reach are verified by
///         Step3 after broadcast (the Test6 executor is a Gnosis proxy, not on this fork).
contract SimUpgradeExecutorArbitrum is UpgradeExecutorBase {
    function run() public {
        PoaManagerHub hub = PoaManagerHub(payable(ARB_HUB));
        console.log("\n=== SIM: Executor upgrade for ZK Email (Arbitrum fork, cross-chain) ===");

        address before = IPoaManagerViewExec(ARB_POA_MANAGER).getCurrentImplementationById(EXECUTOR_ID);
        vm.deal(HUDSON, 1 ether);
        vm.startPrank(HUDSON);
        address impl = _ddDeployExecutor();
        require(impl != before, "sim: Executor v-zkemail-1 already live");
        ReviewedRelease.upgrade(hub, "Executor", impl, VERSION);
        vm.stopPrank();

        require(
            IPoaManagerViewExec(ARB_POA_MANAGER).getCurrentImplementationById(EXECUTOR_ID) == impl,
            "sim: Executor beacon not upgraded"
        );
        console.log("  Executor impl before:", before);
        console.log("  Executor impl after: ", impl);
        console.log("PASS: cross-chain Executor upgrade verified on an Arbitrum fork (local hub effect).");
    }
}
