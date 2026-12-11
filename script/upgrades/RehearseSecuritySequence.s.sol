// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {SimSecurityCandidateStaging, VerifySecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {SimExecutorUpgrade, VerifyExecutorUpgrade} from "./UpgradeProtocolExecutor.s.sol";
import {RehearseTreasuryUpgrade} from "./RehearseTreasuryUpgrade.s.sol";
import {RehearseGovernanceFactory} from "./RehearseGovernanceFactory.s.sol";
import {RehearsePaymasterBacking} from "./RehearsePaymasterBacking.s.sol";
import {RehearseWalletBeacon} from "./RehearseWalletBeacon.s.sol";
import {RehearseRegistryAndModules} from "./RehearseRegistryAndModules.s.sol";

/// @notice Exercise the chain-local migrations in sequence on the very same fork.
/// Funding and wallet adoption are hypothetical owner actions. Production readiness is
/// evaluated independently against original chain state by the release runner.
contract RehearseSecuritySequence is Script {
    function run(
        string calldata plan,
        bytes32 digest,
        address[] calldata wallets,
        bytes32[] calldata orgIds,
        bytes32 backingDigest
    ) external returns (uint256 followers, uint256 walletsChecked, uint256 modeledTopUp, address modeledRouter) {
        vm.activeFork();
        require(block.chainid == 42161 || block.chainid == 100, "unexpected chain");
        uint256 staged = SimSecurityCandidateStaging(
                _helper("StageSecurityCandidates.s.sol:SimSecurityCandidateStaging")
            ).run(plan, digest);
        require(staged == 25, "incomplete candidate package");

        address executor;
        (executor, followers) = SimExecutorUpgrade(_helper("UpgradeProtocolExecutor.s.sol:SimExecutorUpgrade")).run();
        (address deployer, address factory) = RehearseGovernanceFactory(
                _helper("RehearseGovernanceFactory.s.sol:RehearseGovernanceFactory")
            ).run(plan, digest);
        uint256 educationProxies;
        bool switched;
        (educationProxies,, switched, modeledRouter) = RehearseRegistryAndModules(
                _helper("RehearseRegistryAndModules.s.sol:RehearseRegistryAndModules")
            ).runWithReplacement(plan, digest);
        require(educationProxies > 0 && switched == (modeledRouter != address(0)), "registry rehearsal mismatch");
        RehearseTreasuryUpgrade(_helper("RehearseTreasuryUpgrade.s.sol:RehearseTreasuryUpgrade")).runAll(plan, digest);
        modeledTopUp = RehearsePaymasterBacking(_helper("RehearsePaymasterBacking.s.sol:RehearsePaymasterBacking"))
            .rehearseFunding(plan, digest, orgIds, backingDigest);
        (walletsChecked,,) =
            RehearseWalletBeacon(_helper("RehearseWalletBeacon.s.sol:RehearseWalletBeacon")).run(plan, digest, wallets);

        (address installed,) =
            VerifyExecutorUpgrade(_helper("UpgradeProtocolExecutor.s.sol:VerifyExecutorUpgrade")).run();
        require(installed == executor && followers > 0 && walletsChecked == wallets.length, "combined inventory");
        PoaManager manager = PoaManager(
            block.chainid == 42161
                ? 0xFF585Fae4A944cD173B19158C6FC5E08980b0815
                : 0x794fD39e75140ee1545B1B022E5486B7c863789b
        );
        require(manager.getCurrentImplementationById(keccak256("OrgDeployer")) == deployer, "deployer changed");
        _checkRoot(manager, "OrgRegistry", "v4");
        _checkRoot(manager, "EducationHub", "v6");
        _checkRoot(manager, "AuthorityRouter", "v2");
        _checkRoot(manager, "TaskManager", "v10");
        _checkRoot(manager, "PaymentManager", "v5");
        _checkRoot(manager, "PaymasterHub", "v21");
        _checkRoot(manager, "UniversalAccountRegistry", "v5");
        _checkRoot(manager, "PasskeyAccount", "v4");
        PaymasterHub paymaster = PaymasterHub(
            payable(block.chainid == 42161
                    ? 0xD6659bCaFAdCB9CC2F57B7aE923c7F1Ca4438a11
                    : 0xdEf1038C297493c0b5f82F0CDB49e929B53B4108)
        );
        (bool initialized, uint256 claims, uint256 fund, uint256 deposit) = paymaster.getLiquidity();
        require(initialized && deposit >= claims + fund, "combined ledger is unbacked");
        OrgRegistry orgs = OrgRegistry(
            block.chainid == 42161
                ? 0x7B023B9566b96616D54935AE8De80579c93f62aC
                : 0x3744b372abc41589226313F2bB1dB3aCAa22A854
        );
        if (switched) {
            require(
                orgs.getHats() == modeledRouter && paymaster.HATS() == modeledRouter, "modeled reader pointers changed"
            );
        }
        (address installedFactory,,) = OrgDeployer(0x1Ad59E785E3aec1c53069f78bEcC24EcFE6a5d1c).factories();
        require(installedFactory == factory, "factory changed");
        VerifySecurityCandidateStaging(_helper("StageSecurityCandidates.s.sol:VerifySecurityCandidateStaging"))
            .run(plan, digest);
    }

    function _checkRoot(PoaManager manager, string memory kind, string memory version) private view {
        address expected = manager.registry().getImplementation(kind, version);
        require(
            expected != address(0) && manager.getCurrentImplementationById(keccak256(bytes(kind))) == expected
                && manager.registry().getLatestImplementation(kind) == expected,
            "combined root changed"
        );
    }

    // These addresses are local test tooling. Keeping Forge's script runtimes here leaves
    // EIP-170 in force for the actual production creation transactions inside each script.
    function _helper(string memory artifact) private returns (address helper) {
        helper = address(uint160(uint256(keccak256(abi.encode("poa.fork.rehearsal", artifact)))));
        require(helper.code.length == 0 && vm.getNonce(helper) == 0 && helper.balance == 0, "occupied helper address");
        bytes memory code = vm.getDeployedCode(artifact);
        require(code.length != 0, "missing script artifact");
        vm.etch(helper, code);
        vm.allowCheatcodes(helper);
    }
}
