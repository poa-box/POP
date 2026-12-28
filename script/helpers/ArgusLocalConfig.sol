// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {OrgDeployer, ITaskManagerBootstrap} from "../../src/OrgDeployer.sol";
import {RoleConfigStructs} from "../../src/libs/RoleConfigStructs.sol";
import {IHybridVotingInit} from "../../src/libs/ModuleDeploymentLib.sol";
import {TaskPerm} from "../../src/libs/TaskPerm.sol";

/// @notice Shared seed for the disposable three-researcher acceptance environment.
/// @dev A test fixture, not a mainnet deployment script. No private keys or network configuration.
library ArgusLocalConfig {
    function paramsFor(bytes32 orgId, address registry, address founder, address[] memory agents)
        internal
        pure
        returns (OrgDeployer.DeploymentParams memory p)
    {
        require(agents.length == 3, "three distinct test identities required");
        require(registry != address(0) && founder != address(0), "missing fixture address");
        for (uint256 i; i < agents.length; ++i) {
            require(agents[i] != address(0) && agents[i] != founder, "invalid test identity");
            for (uint256 j; j < i; ++j) {
                require(agents[i] != agents[j], "duplicate test identity");
            }
        }

        p.orgId = orgId;
        p.orgName = "Argus II local";
        p.registryAddr = registry;
        p.deployerAddress = founder;
        p.autoUpgrade = false;
        p.roles = new RoleConfigStructs.RoleConfig[](1);
        p.roles[0] = RoleConfigStructs.RoleConfig({
            name: "Research agent",
            image: "",
            metadataCID: bytes32(0),
            canVote: true,
            open: false,
            maxMembers: 5,
            vouching: RoleConfigStructs.RoleVouchingConfig({enabled: true, quorum: 2, voucherRoleIndex: 0}),
            distribution: RoleConfigStructs.RoleDistributionConfig({mintToDeployer: false, additionalWearers: agents})
        });
        p.groups = new RoleConfigStructs.GroupConfig[](0);
        p.roleAssignments.hybridProposalCreatorRolesBitmap = 1;
        p.roleAssignments.ddVotingRolesBitmap = 1;
        p.roleAssignments.ddCreatorRolesBitmap = 1;
        p.roleAssignments.tokenMemberRolesBitmap = 1;
        // No direct project creation, self-review, budget editing, assignment or token approval.
        p.taskManagerPerms.roleIndices = new uint256[](1);
        p.taskManagerPerms.masks = new uint8[](1);
        p.taskManagerPerms.masks[0] = TaskPerm.CREATE | TaskPerm.CLAIM | TaskPerm.REVIEW;
        p.metadataAdminRoleIndex = 1; // out of range: disabled
        p.paymasterConfig.operatorRoleIndex = 1;
        p.paymasterConfig.autoWhitelistContracts = false;
        p.educationHubConfig.enabled = false;
        p.hybridClasses = new IHybridVotingInit.ClassConfig[](1);
        p.hybridClasses[0] = IHybridVotingInit.ClassConfig({
            strategy: IHybridVotingInit.ClassStrategy.DIRECT,
            slicePct: 100,
            quadratic: false,
            minBalance: 0,
            asset: address(0),
            hatIds: new uint256[](0)
        });
        p.hybridThresholdPct = 51;
        p.ddThresholdPct = 51;
        p.hybridQuorum = 2;
        p.ddQuorum = 2;
        p.tokenName = "Argus Reputation";
        p.tokenSymbol = "ARGREP";
        p.ddInitialTargets = new address[](0);
        p.bootstrap = OrgDeployer.BootstrapConfig({
            projects: new ITaskManagerBootstrap.BootstrapProjectConfig[](0),
            tasks: new ITaskManagerBootstrap.BootstrapTaskConfig[](0)
        });
    }
}
