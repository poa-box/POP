// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {Vm} from "forge-std/Vm.sol";
import {AccessV2PermKeys} from "../../src/libs/AccessV2PermKeys.sol";
import {AccessV2Types} from "../../src/libs/AccessV2Types.sol";
import {RoleConfigStructs} from "../../src/libs/RoleConfigStructs.sol";
import {IHybridVotingInit} from "../../src/libs/ModuleDeploymentLib.sol";
import {ModulesFactory} from "../../src/factories/ModulesFactory.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {Executor} from "../../src/Executor.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {ParticipationToken} from "../../src/ParticipationToken.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {QuickJoin} from "../../src/QuickJoin.sol";
import {IMembershipAuthority} from "../../src/interfaces/IMembershipAuthority.sol";

library ProtocolGenesis {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function paramsFor(address registry, address deployer)
        internal
        view
        returns (OrgDeployer.DeploymentParams memory params)
    {
        // Org metadata from env vars (IPFS CID sha256 digests, optional — defaults to bytes32(0))
        bytes32 orgMetadata = VM.envOr("ORG_METADATA_HASH", bytes32(0));
        string memory memberImage = VM.envOr("MEMBER_ROLE_IMAGE", string(""));
        bytes32 memberMetadata = VM.envOr("MEMBER_ROLE_METADATA", bytes32(0));
        string memory contributorImage = VM.envOr("CONTRIBUTOR_ROLE_IMAGE", string(""));
        bytes32 contributorMetadata = VM.envOr("CONTRIBUTOR_ROLE_METADATA", bytes32(0));

        params.orgId = keccak256("poa");
        params.orgName = "Poa";
        params.metadataHash = orgMetadata;
        params.registryAddr = registry;
        params.deployerAddress = deployer;
        params.deployerUsername = VM.envOr("DEPLOYER_USERNAME", string("hudsonhrh"));
        address[] memory members = VM.envAddress("GENESIS_VOTERS", ",");
        uint256 quorum = VM.envUint("GOVERNANCE_QUORUM");
        uint256 threshold = VM.envUint("GOVERNANCE_THRESHOLD_PCT");
        require(members.length > 0 && members.length <= type(uint32).max && quorum <= members.length, "Invalid quorum");
        require(threshold > 0 && threshold <= 100, "Invalid threshold");
        for (uint256 i; i < members.length; ++i) {
            require(members[i] != address(0) && members[i] != deployer, "Invalid genesis seat");
            for (uint256 j; j < i; ++j) {
                require(members[i] != members[j], "Duplicate genesis seat");
            }
        }
        params.autoUpgrade = false;
        params.hybridQuorum = uint32(quorum);
        params.ddQuorum = uint32(quorum);
        params.hybridThresholdPct = uint8(threshold);
        params.ddThresholdPct = uint8(threshold);

        // --- Roles ---
        params.roles = new RoleConfigStructs.RoleConfig[](2);

        // Role 0: MEMBER (community membership is vouched and carries no governing vote)
        address[] memory emptyAddrs = new address[](0);
        params.roles[0] = RoleConfigStructs.RoleConfig({
            name: "MEMBER",
            image: memberImage,
            metadataCID: memberMetadata,
            canVote: false,
            open: false, // vouch-gated, not self-claimable
            maxMembers: 0,
            vouching: RoleConfigStructs.RoleVouchingConfig({enabled: true, quorum: 1, voucherRoleIndex: 1}),
            distribution: RoleConfigStructs.RoleDistributionConfig({
                mintToDeployer: false, additionalWearers: emptyAddrs
            })
        });

        // Role 1: CONTRIBUTOR (closed governing seats assigned by the executor)
        params.roles[1] = RoleConfigStructs.RoleConfig({
            name: "CONTRIBUTOR",
            image: contributorImage,
            metadataCID: contributorMetadata,
            canVote: true,
            open: false,
            maxMembers: uint32(members.length),
            vouching: RoleConfigStructs.RoleVouchingConfig({enabled: false, quorum: 0, voucherRoleIndex: 0}),
            distribution: RoleConfigStructs.RoleDistributionConfig({mintToDeployer: false, additionalWearers: members})
        });

        // --- Groups ---
        // "Contributors" is the group restricted polls and manager delegation point at.
        params.groups = new RoleConfigStructs.GroupConfig[](1);
        uint256[] memory contributorOnly = new uint256[](1);
        contributorOnly[0] = 1;
        params.groups[0] = RoleConfigStructs.GroupConfig({name: "Contributors", memberRoleIndices: contributorOnly});

        // Every independent genesis seat initially has one vote. Token weighting can be
        // introduced by the organization after its first distribution.
        params.hybridClasses = new IHybridVotingInit.ClassConfig[](1);
        params.hybridClasses[0] = IHybridVotingInit.ClassConfig({
            strategy: IHybridVotingInit.ClassStrategy.DIRECT,
            slicePct: 100,
            quadratic: false,
            minBalance: 0,
            asset: address(0),
            hatIds: new uint256[](0)
        });

        // --- Role Assignments ---
        // quickJoinRoles: empty (must be vouched for MEMBER)
        // tokenMemberRoles: [0, 1] → bitmap = 0b11 = 3
        // tokenApproverRoles: [1] → bitmap = 0b10 = 2
        // taskCreatorRoles: [1] → bitmap = 2
        // educationCreatorRoles: [1] → bitmap = 2
        // educationMemberRoles: [0, 1] → bitmap = 3
        // hybridProposalCreatorRoles: [1] → bitmap = 2
        // ddVotingRoles: [1] → bitmap = 2
        // ddCreatorRoles: [1] → bitmap = 2
        params.roleAssignments = OrgDeployer.RoleAssignments({
            quickJoinRolesBitmap: 0,
            tokenMemberRolesBitmap: 3,
            tokenApproverRolesBitmap: 2,
            taskCreatorRolesBitmap: 2,
            educationCreatorRolesBitmap: 2,
            educationMemberRolesBitmap: 3,
            hybridProposalCreatorRolesBitmap: 2,
            ddVotingRolesBitmap: 2,
            ddCreatorRolesBitmap: 2
        });

        // --- Other Config ---
        params.ddInitialTargets = new address[](0);
        params.metadataAdminRoleIndex = 1; // CONTRIBUTOR holds SUBJECT_RENAME
        params.educationHubConfig = ModulesFactory.EducationHubConfig({enabled: true});
        params.passkeyEnabled = false;
        // bootstrap is left default (empty)
        params.paymasterConfig.operatorRoleIndex = type(uint256).max; // skip operator, admin-subject only
    }

    /// @dev Call outside the broadcast. The canonical OZ proxy embeds its beacon in runtime.
    function verifyProxy(address proxy, address beacon) internal {
        require(
            proxy.codehash == address(new BeaconProxy(beacon, "")).codehash, "Wrong governance proxy or dispatch beacon"
        );
    }

    function paymasterAuthorityReady(PaymasterHub paymaster, address expectedRegistrar, address expectedManager)
        internal
        view
        returns (bool)
    {
        return expectedRegistrar.code.length != 0 && expectedManager.code.length != 0
            && paymaster.orgRegistrar() == expectedRegistrar && paymaster.POA_MANAGER() == expectedManager;
    }

    function onboardingReady(PaymasterHub paymaster, address expectedRegistry) internal view returns (bool) {
        PaymasterHub.OnboardingConfig memory onboarding = paymaster.getOnboardingConfig();
        return expectedRegistry != address(0) && onboarding.enabled && onboarding.accountRegistry == expectedRegistry;
    }

    function verifySeats(
        OrgRegistry registry,
        bytes32 org,
        HybridVoting governor,
        IMembershipAuthority authority,
        address[] memory voters
    ) internal view {
        uint256 voterRole = registry.getRoleHat(org, 1);
        HybridVoting.ClassConfig[] memory classes = governor.getClasses();
        require(
            classes.length == 1 && classes[0].strategy == HybridVoting.ClassStrategy.DIRECT
                && classes[0].slicePct == 100 && classes[0].hatIds.length == 1 && classes[0].hatIds[0] == voterRole
                && governor.classSubjectOf(governor.classIdOfIndex(0)) == 0,
            "Wrong genesis classes"
        );
        (uint32 vouches,,) = authority.vouchConfig(voterRole);
        IMembershipAuthority.SubjectInfo memory seat = authority.getSubject(voterRole);
        require(
            seat.exists && seat.kind == AccessV2Types.SubjectKind.Role && seat.maxMembers == voters.length
                && !authority.subjectDefaultAllow(voterRole) && !authority.paused() && vouches == 0
                && authority.getManagerConfig(voterRole).caps == 0,
            "Unrestricted voting seats"
        );
        require(authority.memberCount(voterRole) == voters.length, "Unexpected contributor seats");
        _onlySubject(authority, AccessV2PermKeys.DD_VOTE, voterRole);
        _onlySubject(authority, AccessV2PermKeys.DD_CREATE, voterRole);
        _onlySubject(authority, AccessV2PermKeys.HV_CREATE, voterRole);
        for (uint256 i; i < voters.length; ++i) {
            IMembershipAuthority.Rule memory rule = authority.getRule(voterRole, voters[i]);
            require(
                voters[i] != address(0) && authority.isMember(voterRole, voters[i])
                    && rule.kind == AccessV2Types.RuleKind.Grant && rule.author == AccessV2Types.RuleAuthor.Governance
                    && authority.hasPerm(voters[i], AccessV2PermKeys.HV_CREATE, bytes32(0)) != 0,
                "Unverified voter seat"
            );
            for (uint256 j; j < i; ++j) {
                require(voters[j] != voters[i], "Duplicate genesis seat");
            }
        }
        address executor = governor.executor();
        address quickJoin = registry.getOrgContract(org, keccak256("QuickJoin"));
        require(
            Executor(payable(executor)).membershipAuthority() == address(authority)
                && Executor(payable(executor)).isAuthorizedHatMinter(quickJoin)
                && QuickJoin(quickJoin).executor() == executor
                && QuickJoin(quickJoin).membershipAuthority() == address(authority)
                && authority.subjectsWithKey(AccessV2PermKeys.QJ_AUTOJOIN, bytes32(0)).length == 0
                && registry.proxyOf(org, keccak256("ZkEmailInvites")) == address(0),
            "Unexpected hat issuance"
        );
        ParticipationToken token = ParticipationToken(registry.getOrgContract(org, keccak256("ParticipationToken")));
        (uint256 epochCap, uint256 delegatedCap,) = token.issuanceLimits();
        require(
            token.executor() == executor && token.membershipAuthority() == address(authority) && epochCap == 0
                && delegatedCap == 0 && token.totalSupply() == 0,
            "Unexpected genesis issuance"
        );
    }

    function _onlySubject(IMembershipAuthority authority, bytes32 key, uint256 voterRole) private view {
        uint256[] memory subjects = authority.subjectsWithKey(key, bytes32(0));
        require(subjects.length == 1 && subjects[0] == voterRole, "Wrong genesis permissions");
    }

    /// @dev Handoff uses the canonical fresh org deployment as the provenance boundary. Check the
    /// whole interval, including entries which do not appear in a getter for currently active seats.
    function verifyHistory(OrgRegistry registry, bytes32 org, address authority, address executor, uint256 fromBlock)
        internal
    {
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = keccak256("OrgRegistered(bytes32,address,bytes,bytes32)");
        topics[1] = org;
        Vm.EthGetLogs[] memory creation = VM.eth_getLogs(fromBlock, fromBlock, address(registry), topics);
        require(creation.length == 1 && !creation[0].removed, "Wrong governance deployment block");
        bytes32 genesis = creation[0].transactionHash;
        address quickJoin = registry.getOrgContract(org, keccak256("QuickJoin"));
        topics = new bytes32[](1);
        topics[0] = keccak256("HatMinterAuthorized(address,bool)");
        Vm.EthGetLogs[] memory minters = VM.eth_getLogs(fromBlock, fromBlock, executor, topics);
        topics = new bytes32[](2);
        topics[1] = bytes32(registry.getRoleHat(org, 1));
        topics[0] = keccak256("EmailVerifiedSet(uint256,address,bool)");
        require(VM.eth_getLogs(fromBlock, fromBlock, authority, topics).length == 0, "Attested voting seats");
        topics[0] = keccak256("RuleSet(uint256,address,uint8,uint8,bool)");
        Vm.EthGetLogs[] memory rules = VM.eth_getLogs(fromBlock, fromBlock, authority, topics);
        verifyReceipts(genesis, quickJoin, VM.envAddress("GENESIS_VOTERS", ","), minters, rules);

        // Many public RPCs limit log ranges. The registry event authenticates the first block.
        // Later blocks must contain no additional admission event for the governing seats.
        uint256 chunk = VM.envOr("GOVERNANCE_LOG_BLOCK_RANGE", uint256(10_000));
        require(chunk > 0, "Zero governance log range");
        uint256 first = fromBlock + 1;
        while (first <= block.number) {
            uint256 last = block.number - first < chunk ? block.number : first + chunk - 1;
            topics = new bytes32[](1);
            topics[0] = keccak256("HatMinterAuthorized(address,bool)");
            require(VM.eth_getLogs(first, last, executor, topics).length == 0, "Changed hat minters");
            topics = new bytes32[](2);
            topics[1] = bytes32(registry.getRoleHat(org, 1));
            topics[0] = keccak256("EmailVerifiedSet(uint256,address,bool)");
            require(VM.eth_getLogs(first, last, authority, topics).length == 0, "Attested voting seats");
            topics[0] = keccak256("RuleSet(uint256,address,uint8,uint8,bool)");
            require(VM.eth_getLogs(first, last, authority, topics).length == 0, "Changed genesis admission");
            first = last + 1;
        }
    }

    function verifyReceipts(
        bytes32 genesis,
        address quickJoin,
        address[] memory voters,
        Vm.EthGetLogs[] memory minters,
        Vm.EthGetLogs[] memory rules
    ) internal pure {
        require(
            minters.length == 1 && !minters[0].removed && minters[0].transactionHash == genesis
                && minters[0].topics[1] == bytes32(uint256(uint160(quickJoin))) && abi.decode(minters[0].data, (bool)),
            "Unexpected minter history"
        );
        require(rules.length == voters.length, "Unexpected voting grants");
        for (uint256 i; i < rules.length; ++i) {
            require(
                !rules[i].removed && rules[i].transactionHash == genesis
                    && rules[i].topics[2] == bytes32(uint256(uint160(voters[i]))),
                "Unexpected genesis grant"
            );
        }
    }
}
