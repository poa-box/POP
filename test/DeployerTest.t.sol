// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.21;

/// @title DeployerTest — authority-native new-org deployment
/// @notice Exercises the full OrgDeployer path end to end: Executor → MembershipAuthority (born
///         initialized + paused, seeded from the deploy params) → QuickJoin/ParticipationToken →
///         functional modules → voting → paymaster registration → module repoint + genesis
///         memberships + unpause.
/// @dev No fork: Access v2 orgs never read Hats Protocol, so a MockHats pointer is all the Executor
///      and the shared registries need. Doubles as the shared infra base for ZkEmailOrgFlow.

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {PoaManager} from "../src/PoaManager.sol";
import {ImplementationRegistry} from "../src/ImplementationRegistry.sol";
import {OrgRegistry, NotOrgMetadataAdmin, NotRegistryAdmin, InvalidParam} from "../src/OrgRegistry.sol";
import {OrgDeployer, ITaskManagerBootstrap} from "../src/OrgDeployer.sol";
import {GovernanceFactory} from "../src/factories/GovernanceFactory.sol";
import {RehearseVotingCutover} from "../script/upgrades/RehearseVotingCutover.s.sol";
import {AccessFactory} from "../src/factories/AccessFactory.sol";
import {ModulesFactory} from "../src/factories/ModulesFactory.sol";
import {Executor, IExecutor} from "../src/Executor.sol";
import {HybridVoting} from "../src/HybridVoting.sol";
import {DirectDemocracyVoting} from "../src/DirectDemocracyVoting.sol";
import {QuickJoin} from "../src/QuickJoin.sol";
import {ParticipationToken} from "../src/ParticipationToken.sol";
import {TaskManager} from "../src/TaskManager.sol";
import {EducationHub} from "../src/EducationHub.sol";
import {PaymentManager} from "../src/PaymentManager.sol";
import {PaymasterHub} from "../src/PaymasterHub.sol";
import {PasskeyAccount} from "../src/PasskeyAccount.sol";
import {PasskeyAccountFactory} from "../src/PasskeyAccountFactory.sol";
import {UniversalAccountRegistry} from "../src/UniversalAccountRegistry.sol";
import {MembershipAuthority} from "../src/MembershipAuthority.sol";
import {AuthorityRouter} from "../src/AuthorityRouter.sol";
import {PaymasterHubErrors} from "../src/libs/PaymasterHubErrors.sol";
import {IMembershipAuthority} from "../src/interfaces/IMembershipAuthority.sol";
import {AccessV2Types} from "../src/libs/AccessV2Types.sol";
import {AccessV2Ids} from "../src/libs/AccessV2Ids.sol";
import {AccessV2PermKeys} from "../src/libs/AccessV2PermKeys.sol";
import {RoleConfigStructs} from "../src/libs/RoleConfigStructs.sol";
import {SwitchableBeacon} from "../src/SwitchableBeacon.sol";
import {ModuleTypes} from "../src/libs/ModuleTypes.sol";
import {TaskPerm} from "../src/libs/TaskPerm.sol";
import {BudgetLib} from "../src/libs/BudgetLib.sol";
import {VotingErrors} from "../src/libs/VotingErrors.sol";
import {IHybridVotingInit} from "../src/libs/ModuleDeploymentLib.sol";
import {ProtocolTimelock} from "../src/ProtocolTimelock.sol";
import {ProtocolCustody} from "../script/helpers/ProtocolCustody.sol";
import {PoaManagerHub} from "../src/crosschain/PoaManagerHub.sol";
import {ProtocolGenesis} from "../script/helpers/ProtocolGenesis.sol";
import {DefaultGlobalRules} from "../script/helpers/DefaultGlobalRules.sol";
import {ArgusLocalConfig} from "../script/helpers/ArgusLocalConfig.sol";
import {MockHats} from "./mocks/MockHats.sol";

contract DeployerTest is Test {
    /*–––– infra ––––*/
    ImplementationRegistry implRegistry;
    PoaManager poaManager;
    OrgRegistry orgRegistry;
    OrgDeployer deployer;
    GovernanceFactory governanceFactory;
    AccessFactory accessFactory;
    ModulesFactory modulesFactory;
    PaymasterHub paymasterHub;
    PasskeyAccountFactory universalPasskeyFactory;
    MockHats mockHats;

    /*–––– addresses ––––*/
    address public constant poaAdmin = address(1);
    address public constant ENTRY_POINT_V07 = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    address public constant orgOwner = address(2);
    address public constant POA_GUARDIAN = address(0x600D);
    address public constant voter1 = address(3);
    address public constant voter2 = address(4);

    /*–––– ids ––––*/
    bytes32 public constant ORG_ID = keccak256("AUTO-UPGRADE-ORG");

    address accountRegProxy;

    /// @dev Role indices used by the default two-role fixture.
    uint256 internal constant ROLE_DEFAULT = 0;
    uint256 internal constant ROLE_EXECUTIVE = 1;

    /*══════════════════════════════════════════ SET-UP ══════════════════════════════════════════*/

    function setUp() public virtual {
        mockHats = new MockHats();
        // Fresh hub activation verifies the starting EntryPoint deposit before issuing credit.
        vm.etch(ENTRY_POINT_V07, hex"00");
        vm.mockCall(ENTRY_POINT_V07, abi.encodeWithSignature("balanceOf(address)"), abi.encode(uint256(0)));

        ImplementationRegistry implRegistryImpl = new ImplementationRegistry();

        vm.startPrank(poaAdmin);

        poaManager = new PoaManager(address(0));

        OrgRegistry orgRegistryImpl = new OrgRegistry();
        OrgDeployer deployerImpl = new OrgDeployer();

        poaManager.addContractType("ImplementationRegistry", address(implRegistryImpl));
        address implRegBeacon = poaManager.getBeaconById(keccak256("ImplementationRegistry"));
        implRegistry = ImplementationRegistry(
            address(new BeaconProxy(implRegBeacon, abi.encodeWithSignature("initialize(address)", poaAdmin)))
        );
        poaManager.updateImplRegistry(address(implRegistry));
        implRegistry.registerImplementation("ImplementationRegistry", "v1", address(implRegistryImpl), true);
        implRegistry.transferOwnership(address(poaManager));

        poaManager.addContractType("OrgRegistry", address(orgRegistryImpl));
        poaManager.addContractType("OrgDeployer", address(deployerImpl));

        address orgRegBeacon = poaManager.getBeaconById(keccak256("OrgRegistry"));
        address deployerBeacon = poaManager.getBeaconById(keccak256("OrgDeployer"));

        orgRegistry = OrgRegistry(
            address(
                new BeaconProxy(
                    orgRegBeacon, abi.encodeWithSignature("initialize(address,address)", poaAdmin, address(mockHats))
                )
            )
        );

        governanceFactory = new GovernanceFactory();
        accessFactory = new AccessFactory();
        modulesFactory = new ModulesFactory();

        PaymasterHub paymasterHubImpl = new PaymasterHub();
        poaManager.addContractType("PaymasterHub", address(paymasterHubImpl));
        address paymasterHubBeacon = poaManager.getBeaconById(keccak256("PaymasterHub"));
        paymasterHub = PaymasterHub(
            payable(address(
                    new BeaconProxy(
                        paymasterHubBeacon,
                        abi.encodeWithSignature(
                            "initialize(address,address,address)",
                            ENTRY_POINT_V07,
                            address(mockHats),
                            address(poaManager)
                        )
                    )
                ))
        );

        deployer = OrgDeployer(
            address(
                new BeaconProxy(
                    deployerBeacon,
                    abi.encodeWithSignature(
                        "initialize(address,address,address,address,address,address,address)",
                        address(governanceFactory),
                        address(accessFactory),
                        address(modulesFactory),
                        address(poaManager),
                        address(orgRegistry),
                        address(mockHats),
                        address(paymasterHub)
                    )
                )
            )
        );

        vm.stopPrank();
        vm.prank(address(poaManager));
        paymasterHub.setOrgRegistrar(address(deployer));
        vm.startPrank(poaAdmin);

        orgRegistry.transferOwnership(address(deployer));

        /*–– register per-org module implementations ––*/
        poaManager.addContractType("Executor", address(new Executor()));
        poaManager.addContractType("MembershipAuthority", address(new MembershipAuthority()));
        poaManager.addContractType("HybridVoting", address(new HybridVoting()));
        poaManager.addContractType("DirectDemocracyVoting", address(new DirectDemocracyVoting()));
        poaManager.addContractType("QuickJoin", address(new QuickJoin()));
        poaManager.addContractType("ParticipationToken", address(new ParticipationToken()));
        poaManager.addContractType("TaskManager", address(new TaskManager()));
        poaManager.addContractType("EducationHub", address(new EducationHub()));
        poaManager.addContractType("PaymentManager", address(new PaymentManager()));
        poaManager.addContractType("UniversalAccountRegistry", address(new UniversalAccountRegistry()));

        address accRegBeacon = poaManager.getBeaconById(keccak256("UniversalAccountRegistry"));
        accountRegProxy =
            address(new BeaconProxy(accRegBeacon, abi.encodeWithSignature("initialize(address)", poaAdmin)));

        /*–– passkey infrastructure (mirrors DeployInfrastructure.s.sol) ––*/
        poaManager.addContractType("PasskeyAccount", address(new PasskeyAccount()));
        poaManager.addContractType("PasskeyAccountFactory", address(new PasskeyAccountFactory()));
        universalPasskeyFactory = PasskeyAccountFactory(
            address(
                new BeaconProxy(
                    poaManager.getBeaconById(keccak256("PasskeyAccountFactory")),
                    abi.encodeWithSignature(
                        "initialize(address,address,address,uint48)",
                        address(poaManager),
                        poaManager.getBeaconById(keccak256("PasskeyAccount")),
                        POA_GUARDIAN,
                        uint48(7 days)
                    )
                )
            )
        );
        poaManager.adminCall(
            address(deployer),
            abi.encodeWithSignature("setUniversalPasskeyFactory(address)", address(universalPasskeyFactory))
        );
        UniversalAccountRegistry(accountRegProxy).setPasskeyFactory(address(universalPasskeyFactory));

        vm.stopPrank();
    }

    /*══════════════════════════════════════════ TESTS ══════════════════════════════════════════*/

    function testVersionIdentifiesAccessV2ABI() public view {
        assertEq(deployer.VERSION(), "2.0.0");
    }

    function testDeploy_registersFounderUsernameBySignature() public {
        uint256 founderKey = 0xA11CE;
        address founder = vm.addr(founderKey);
        UniversalAccountRegistry registry = UniversalAccountRegistry(accountRegProxy);
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.deployerAddress = founder;
        params.deployerUsername = "newfounder";
        params.regDeadline = block.timestamp + 1 hours;
        params.regSignature = _signDeployerRegistration(founderKey, params);

        // A different account submits the deployment; the founder's signature authorizes registration.
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);

        assertEq(registry.getUsername(founder), "newfounder", "factory forwards founder registration");
        assertEq(registry.getAddressOfUsername("newfounder"), founder, "username belongs to the signer");
        assertEq(registry.nonces(founder), 1, "registration consumes exactly one nonce");
        assertEq(registry.getUsername(orgOwner), "", "sponsor does not receive the founder's username");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.EXECUTOR_ID), result.executor);
        assertTrue(IMembershipAuthority(result.membershipAuthority).isMember(_roleSubject(ROLE_DEFAULT), founder));
        assertFalse(IMembershipAuthority(result.membershipAuthority).paused(), "full deployment completes");
    }

    function testDeploy_keepsExistingFounderUsernameWithoutRevalidatingSignature() public {
        UniversalAccountRegistry registry = UniversalAccountRegistry(accountRegProxy);
        vm.prank(orgOwner);
        registry.registerAccount("existingfounder");
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.deployerUsername = "replacement";
        params.regDeadline = block.timestamp + 1 hours;
        // Nonempty input enters the optional-registration branch. This invalid signature would
        // revert if the factory failed to skip registration after finding the existing username.
        params.regSignature = hex"01";

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);

        assertEq(registry.getUsername(orgOwner), "existingfounder", "existing registration is preserved");
        assertEq(registry.getAddressOfUsername("replacement"), address(0), "replacement is not reserved");
        assertEq(registry.nonces(orgOwner), 0, "skipped registration does not consume a nonce");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.EXECUTOR_ID), result.executor);
        assertFalse(IMembershipAuthority(result.membershipAuthority).paused(), "full deployment completes");
    }

    function testDeploy_invalidFounderSignatureRollsBackAndCanRetry() public {
        uint256 founderKey = 0xA11CE;
        address founder = vm.addr(founderKey);
        UniversalAccountRegistry registry = UniversalAccountRegistry(accountRegProxy);
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.deployerAddress = founder;
        params.deployerUsername = "newfounder";
        params.regDeadline = block.timestamp + 1 hours;
        params.regSignature = _signDeployerRegistration(0xB0B, params);

        vm.prank(orgOwner);
        vm.expectRevert(UniversalAccountRegistry.InvalidSigner.selector);
        deployer.deployFullOrg(params);

        assertEq(registry.getUsername(founder), "", "failed registration leaves the founder unregistered");
        assertEq(registry.getAddressOfUsername("newfounder"), address(0), "failed registration reserves no name");
        assertEq(registry.nonces(founder), 0, "failed registration consumes no nonce");
        assertEq(orgRegistry.orgCount(), 0, "org bootstrap rolls back with registration failure");
        assertEq(orgRegistry.proxyOf(ORG_ID, ModuleTypes.EXECUTOR_ID), address(0));

        // Retrying the same org and nonce proves neither bootstrap state nor the deployer guard is stuck.
        params.regSignature = _signDeployerRegistration(founderKey, params);
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);

        assertEq(registry.getUsername(founder), "newfounder");
        assertEq(registry.nonces(founder), 1);
        assertEq(orgRegistry.orgCount(), 1);
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.EXECUTOR_ID), result.executor);
    }

    function testFullOrgDeployment_registersEveryModule() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);

        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.EXECUTOR_ID), r.executor, "executor");
        assertEq(
            orgRegistry.getOrgContract(ORG_ID, ModuleTypes.MEMBERSHIP_AUTHORITY_ID),
            r.membershipAuthority,
            "authority registered in its deploy tx"
        );
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.QUICK_JOIN_ID), r.quickJoin, "quickJoin");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.PARTICIPATION_TOKEN_ID), r.participationToken, "token");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.TASK_MANAGER_ID), r.taskManager, "taskManager");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.EDUCATION_HUB_ID), r.educationHub, "educationHub");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.PAYMENT_MANAGER_ID), r.paymentManager, "paymentManager");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.HYBRID_VOTING_ID), r.hybridVoting, "hybridVoting");
        assertEq(orgRegistry.getOrgContract(ORG_ID, ModuleTypes.DIRECT_DEMOCRACY_VOTING_ID), r.directDemocracyVoting);

        // No Hats tree is created: nothing registers an EligibilityModule or a ToggleModule.
        // `proxyOf` is the non-reverting probe — `getOrgContract` reverts ContractUnknown on a miss.
        assertEq(orgRegistry.proxyOf(ORG_ID, ModuleTypes.ELIGIBILITY_MODULE_ID), address(0), "no EM");
        assertEq(orgRegistry.proxyOf(ORG_ID, ModuleTypes.TOGGLE_MODULE_ID), address(0), "no toggle");
    }

    /// @notice Subject ids are derivable from the authority address alone — the deployer never reads
    ///         them back, so a drift between allocation order and derivation must fail loudly here.
    function testSubjectIds_derivedFromAuthorityAddress() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        address a = r.membershipAuthority;

        assertEq(orgRegistry.getTopHat(ORG_ID), AccessV2Ids.newSubjectId(a, 1), "admin subject is index 0");
        assertEq(orgRegistry.getRoleHat(ORG_ID, ROLE_DEFAULT), AccessV2Ids.newSubjectId(a, 2), "role 0");
        assertEq(orgRegistry.getRoleHat(ORG_ID, ROLE_EXECUTIVE), AccessV2Ids.newSubjectId(a, 3), "role 1");
        // Groups follow the roles, so the Executives group is the third allocated subject.
        assertEq(orgRegistry.getRoleHat(ORG_ID, 2), AccessV2Ids.newSubjectId(a, 4), "group 0");

        // Every new-style id is below the Hats namespace floor and self-routes to this authority.
        assertLt(AccessV2Ids.newSubjectId(a, 2), AccessV2Ids.HATS_NAMESPACE_FLOOR);
        assertEq(AccessV2Ids.embeddedAuthority(AccessV2Ids.newSubjectId(a, 2)), a);
    }

    function testProtocolGenesis_verifiesEmbeddedBeaconForDeployedGovernor() public {
        OrgDeployer.DeploymentResult memory org = _deployDefaultOrg(ORG_ID);
        bytes32 id = keccak256(abi.encodePacked(ORG_ID, keccak256("HybridVoting")));
        ProtocolGenesis.verifyProxy(org.hybridVoting, orgRegistry.getContractBeacon(id));
        bytes32 ddId = keccak256(abi.encodePacked(ORG_ID, keccak256("DirectDemocracyVoting")));
        address anotherBeacon = orgRegistry.getContractBeacon(ddId);
        vm.expectRevert("Wrong governance proxy or dispatch beacon");
        this.verifyGenesisProxy(org.hybridVoting, anotherBeacon);
    }

    function verifyGenesisProxy(address proxy, address beacon) external {
        ProtocolGenesis.verifyProxy(proxy, beacon);
    }

    function testProtocolGenesis_verifiesRealPaymasterOnboardingConfiguration() public {
        assertFalse(ProtocolGenesis.onboardingReady(paymasterHub, accountRegProxy));
        vm.prank(address(poaManager));
        paymasterHub.setOnboardingConfig(0.01 ether, 1000, 3, true, accountRegProxy);
        assertTrue(ProtocolGenesis.onboardingReady(paymasterHub, accountRegProxy));
        assertFalse(ProtocolGenesis.onboardingReady(paymasterHub, address(1)));
        vm.prank(address(poaManager));
        paymasterHub.setOnboardingConfig(0.01 ether, 1000, 3, false, accountRegProxy);
        assertFalse(ProtocolGenesis.onboardingReady(paymasterHub, accountRegProxy));
    }

    function testPaymasterDeploymentCheckRejectsStaleRegistrarAndManager() public {
        assertEq(paymasterHub.orgRegistrar(), address(deployer));
        assertTrue(ProtocolGenesis.paymasterAuthorityReady(paymasterHub, address(deployer), address(poaManager)));
        assertFalse(ProtocolGenesis.paymasterAuthorityReady(paymasterHub, address(deployer), address(orgRegistry)));

        vm.prank(address(poaManager));
        paymasterHub.setOrgRegistrar(address(orgRegistry));
        assertFalse(ProtocolGenesis.paymasterAuthorityReady(paymasterHub, address(deployer), address(poaManager)));
    }

    function testProtocolGenesis_confinesVotingToGovernanceAssignedSeats() public {
        vm.setEnv("GENESIS_VOTERS", vm.toString(voter1));
        vm.setEnv("GOVERNANCE_QUORUM", "1");
        vm.setEnv("GOVERNANCE_THRESHOLD_PCT", "50");
        OrgDeployer.DeploymentParams memory single = ProtocolGenesis.paramsFor(accountRegProxy, orgOwner);
        assertEq(single.hybridQuorum, 1);
        assertEq(single.ddQuorum, 1);
        assertEq(single.hybridThresholdPct, 50);
        assertEq(single.ddThresholdPct, 50);

        vm.setEnv(
            "GENESIS_VOTERS", string.concat(vm.toString(voter1), ",", vm.toString(voter2), ",", vm.toString(address(5)))
        );
        vm.setEnv("GOVERNANCE_QUORUM", "2");
        vm.setEnv("GOVERNANCE_THRESHOLD_PCT", "51");
        OrgDeployer.DeploymentParams memory params = ProtocolGenesis.paramsFor(accountRegProxy, orgOwner);
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);
        IMembershipAuthority authority = IMembershipAuthority(result.membershipAuthority);
        HybridVoting voting = HybridVoting(result.hybridVoting);
        address[] memory voters = params.roles[1].distribution.additionalWearers;
        ProtocolGenesis.verifySeats(orgRegistry, params.orgId, voting, authority, voters);
        uint256 community = orgRegistry.getRoleHat(params.orgId, 0);
        uint256 seat = orgRegistry.getRoleHat(params.orgId, 1);
        address communityMember = makeAddr("community member");
        vm.prank(voter1);
        authority.vouch(community, communityMember);
        vm.prank(communityMember);
        authority.claim(community);
        assertTrue(authority.isMember(community, communityMember));
        assertFalse(authority.eligible(seat, communityMember));
        assertEq(authority.hasPerm(communityMember, AccessV2PermKeys.DD_VOTE, bytes32(0)), 0);
        assertEq(voting.getClasses()[0].hatIds[0], seat);
        ProtocolGenesis.verifySeats(orgRegistry, params.orgId, voting, authority, voters);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        IExecutor.Call[][] memory calls = new IExecutor.Call[][](2);
        calls[0] = new IExecutor.Call[](1);
        PoaManagerHub hub = new PoaManagerHub(address(poaManager), address(mockHats));
        ProtocolTimelock controller = new ProtocolTimelock(result.executor, POA_GUARDIAN, 2 days);
        hub.transferOwnership(address(controller));
        bytes memory checked = ProtocolCustody.ownershipAcceptance(hub, address(controller));
        calls[0][0] = IExecutor.Call(
            address(controller), 0, abi.encodeCall(controller.schedule, (address(controller), 0, checked, 0, 0, 2 days))
        );
        vm.prank(voter1);
        voting.createProposal("base policy check", bytes32(0), 1440, 2, calls, new uint256[](0));
        uint256 id = voting.proposalsCount() - 1;
        uint8[] memory options = new uint8[](1);
        uint8[] memory weights = new uint8[](1);
        weights[0] = 100;
        vm.expectRevert(VotingErrors.Unauthorized.selector);
        vm.prank(communityMember);
        voting.vote(id, options, weights);
        vm.prank(voter1);
        voting.vote(id, options, weights);
        vm.prank(voter2);
        voting.vote(id, options, weights);
        vm.warp(block.timestamp + 3 days + 1);
        (, bool valid) = voting.announceWinner(id);
        assertTrue(valid);
        assertEq(hub.owner(), address(this));
        vm.warp(block.timestamp + 2 days);
        controller.execute(address(controller), 0, checked, 0, 0);
        assertEq(hub.owner(), address(controller));
        assertEq(hub.pendingOwner(), address(0));
        vm.prank(result.executor);
        ParticipationToken(result.participationToken).setIssuanceLimits(100, 1);
        vm.expectRevert("Unexpected genesis issuance");
        this.verifyGenesisSeats(params.orgId, voting, authority, voters);

        vm.startPrank(result.executor);
        ParticipationToken(result.participationToken).setIssuanceLimits(0, 0);
        authority.setPerm(seat, AccessV2PermKeys.QJ_AUTOJOIN, bytes32(0), AccessV2PermKeys.EXISTS_BIT | 1);
        vm.stopPrank();
        vm.expectRevert("Unexpected hat issuance");
        this.verifyGenesisSeats(params.orgId, voting, authority, voters);
    }

    function verifyGenesisSeats(
        bytes32 org,
        HybridVoting voting,
        IMembershipAuthority authority,
        address[] memory voters
    ) external view {
        ProtocolGenesis.verifySeats(orgRegistry, org, voting, authority, voters);
    }

    function testProtocolGenesis_receiptProvenanceAndSeatOrder() public {
        bytes32 genesis = keccak256("canonical org creation");
        address minter = makeAddr("authorized genesis minter");
        address[] memory voters = new address[](2);
        voters[0] = voter1;
        voters[1] = voter2;
        Vm.EthGetLogs[] memory minters = new Vm.EthGetLogs[](1);
        minters[0].topics = new bytes32[](2);
        minters[0].topics[1] = bytes32(uint256(uint160(minter)));
        minters[0].transactionHash = genesis;
        minters[0].data = abi.encode(true);
        Vm.EthGetLogs[] memory seats = new Vm.EthGetLogs[](2);
        for (uint256 i; i < 2; ++i) {
            seats[i].topics = new bytes32[](3);
            seats[i].topics[2] = bytes32(uint256(uint160(voters[i])));
            seats[i].transactionHash = genesis;
        }
        this.verifyReceipts(genesis, minter, voters, minters, seats);
        seats[0].transactionHash = keccak256("later admission");
        vm.expectRevert("Unexpected genesis grant");
        this.verifyReceipts(genesis, minter, voters, minters, seats);
        minters[0].data = abi.encode(false);
        vm.expectRevert("Unexpected minter history");
        this.verifyReceipts(genesis, minter, voters, minters, seats);
    }

    function verifyReceipts(
        bytes32 genesis,
        address minter,
        address[] memory voters,
        Vm.EthGetLogs[] memory minters,
        Vm.EthGetLogs[] memory seats
    ) external pure {
        ProtocolGenesis.verifyReceipts(genesis, minter, voters, minters, seats);
    }

    function testVotingWitnessesFitAUnanimousClassTally() public {
        OrgDeployer.DeploymentResult memory result = _deployDefaultOrg(ORG_ID);
        HybridVoting governor = HybridVoting(result.hybridVoting);
        HybridVoting.ClassConfig[] memory classes = new HybridVoting.ClassConfig[](1);
        uint256[] memory seats = new uint256[](1);
        seats[0] = _roleSubject(ROLE_DEFAULT);
        classes[0] = HybridVoting.ClassConfig(
            HybridVoting.ClassStrategy.ERC20_BAL, 100, false, 1, result.participationToken, seats
        );
        vm.prank(result.executor);
        governor.setClasses(classes);
        address[] memory witnesses = new address[](3);
        witnesses[0] = orgOwner;
        witnesses[1] = address(0xB0A2D);
        witnesses[2] = orgOwner;
        uint256 maximum = type(uint128).max / 100;
        _witnessBalance(result.participationToken, witnesses[0], maximum - 1);
        _witnessBalance(result.participationToken, witnesses[1], 1);
        governanceFactory.validateElectorate(address(governor), witnesses);
        _witnessBalance(result.participationToken, witnesses[1], 2);
        vm.expectRevert(GovernanceFactory.InvalidElectorate.selector);
        governanceFactory.validateElectorate(address(governor), witnesses);

        classes[0].quadratic = true;
        vm.prank(result.executor);
        governor.setClasses(classes);
        _witnessBalance(result.participationToken, witnesses[0], (maximum - 1) ** 2);
        _witnessBalance(result.participationToken, witnesses[1], 3); // floor sqrt(3) is one unit
        governanceFactory.validateElectorate(address(governor), witnesses);
        _witnessBalance(result.participationToken, witnesses[1], 4);
        vm.expectRevert(GovernanceFactory.InvalidElectorate.selector);
        governanceFactory.validateElectorate(address(governor), witnesses);
    }

    function _witnessBalance(address asset, address voter_, uint256 units) private {
        vm.mockCall(
            asset, abi.encodeWithSignature("getPastVotes(address,uint256)", voter_, block.number - 1), abi.encode(units)
        );
    }

    function testDeployInitialIssuancePolicy() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        ModulesFactory.ZkEmailConfig memory noInvites;
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrgWithIssuanceLimits(
            params, noInvites, OrgDeployer.IssuancePolicy(25 ether, 3 ether, 2 ether)
        );
        (uint256 epochCap, uint256 awardCap, uint256 issued) = ParticipationToken(r.participationToken).issuanceLimits();
        assertEq(epochCap, 25 ether);
        assertEq(awardCap, 3 ether);
        assertEq(issued, 0);
        assertEq(EducationHub(r.educationHub).creatorRewardCap(), 2 ether);
    }

    function testGenesisSeed_subjectShape() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        assertEq(auth.subjectCount(), 4, "admin + 2 roles + 1 group");

        IMembershipAuthority.SubjectInfo memory admin = auth.getSubject(_adminSubject());
        assertEq(admin.name, "ADMIN");
        assertEq(uint8(admin.kind), uint8(AccessV2Types.SubjectKind.Role));

        address stranger = address(0xDEAD);
        IMembershipAuthority.SubjectInfo memory open = auth.getSubject(_roleSubject(ROLE_DEFAULT));
        assertEq(open.name, "DEFAULT");
        assertTrue(auth.eligible(_roleSubject(ROLE_DEFAULT), stranger), "the QuickJoin role is default-ALLOW");

        IMembershipAuthority.SubjectInfo memory titled = auth.getSubject(_roleSubject(ROLE_EXECUTIVE));
        assertEq(titled.name, "EXECUTIVE");
        assertFalse(auth.eligible(_roleSubject(ROLE_EXECUTIVE), stranger), "titled roles are deny-by-default");
        assertEq(titled.maxMembers, 5, "cap carried from the deploy params");

        IMembershipAuthority.SubjectInfo memory group = auth.getSubject(_groupSubject(0));
        assertEq(group.name, "Executives");
        assertEq(uint8(group.kind), uint8(AccessV2Types.SubjectKind.Group));
        uint256[] memory members = auth.groupMemberRoles(_groupSubject(0));
        assertEq(members.length, 1);
        assertEq(members[0], _roleSubject(ROLE_EXECUTIVE));
    }

    function testGenesisSeed_persistsRoleMetadataInAuthority() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        bytes32 cid = keccak256("executive-role-metadata");
        params.roles[ROLE_EXECUTIVE].metadataCID = cid;
        params.roles[ROLE_EXECUTIVE].image = "https://example.com/executive.png";

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);
        IMembershipAuthority.SubjectInfo memory role =
            IMembershipAuthority(r.membershipAuthority).getSubject(_roleSubject(ROLE_EXECUTIVE));

        assertEq(role.name, "EXECUTIVE");
        assertEq(role.metadataCID, cid);
        assertEq(role.imageURI, "https://example.com/executive.png");
    }

    function testGenesisRequiresDistinctEligibleVoters() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.hybridQuorum = 2;
        params.roles[0].distribution.additionalWearers = new address[](0);
        vm.prank(orgOwner);
        vm.expectRevert(GovernanceFactory.InvalidElectorate.selector);
        deployer.deployFullOrg(params);
    }

    function testGenesisRequiresReachableWeightedThreshold() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.hybridThresholdPct = 51;
        params.hybridClasses = _buildLegacyClasses(50, 50, false, 4 ether);
        vm.prank(orgOwner);
        vm.expectRevert(GovernanceFactory.InvalidElectorate.selector);
        deployer.deployFullOrg(params);
    }

    function testGenesisOneVoterCanReachConfiguredThresholdWithQuorumDisabled() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roles[0].distribution.additionalWearers = new address[](0);
        params.hybridClasses = _buildLegacyClasses(50, 50, false, 4 ether);
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);
        HybridVoting governor = HybridVoting(result.hybridVoting);
        assertEq(governor.quorum(), 0);
        assertEq(governor.thresholdPct(), 50);
        address[] memory witness = new address[](1);
        witness[0] = orgOwner;
        governanceFactory.validateElectorate(address(governor), witness);

        vm.prank(result.executor);
        governor.setConfig(HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(1)));
        governanceFactory.validateElectorate(address(governor), witness);
        witness[0] = voter1;
        vm.expectRevert(GovernanceFactory.InvalidElectorate.selector);
        governanceFactory.validateElectorate(address(governor), witness);
    }

    function testDeploy_supportsMetadataOnMaximumRoleCount() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roles = new RoleConfigStructs.RoleConfig[](16);
        for (uint256 i; i < 16; ++i) {
            params.roles[i] = _role("METADATA_ROLE", false, false, 0);
            params.roles[i].metadataCID = keccak256(abi.encode("role-metadata", i));
            params.roles[i].image = "ipfs://role-image";
        }
        params.groups = new RoleConfigStructs.GroupConfig[](0);
        params.roleAssignments = _emptyRoleAssignments();
        params.roleAssignments.hybridProposalCreatorRolesBitmap = 1;
        params.roles[0].canVote = true;
        params.roles[0].distribution.mintToDeployer = true;
        params.roles[0].distribution.additionalWearers = new address[](1);
        params.roles[0].distribution.additionalWearers[0] = voter1;
        params.metadataAdminRoleIndex = type(uint256).max;

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        assertEq(auth.subjectCount(), 17, "admin plus the maximum 16 roles");
        IMembershipAuthority.SubjectInfo memory lastRole = auth.getSubject(_roleSubject(15));
        assertEq(lastRole.metadataCID, keccak256(abi.encode("role-metadata", uint256(15))));
        assertEq(lastRole.imageURI, "ipfs://role-image");
    }

    function testDeploy_supportsMaximumRoleCountWithoutMetadata() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roles = new RoleConfigStructs.RoleConfig[](16);
        for (uint256 i; i < 16; ++i) {
            params.roles[i] = _role("ROLE", false, false, 0);
            params.roles[i].image = "";
        }
        params.groups = new RoleConfigStructs.GroupConfig[](0);
        params.roleAssignments = _emptyRoleAssignments();
        params.roleAssignments.hybridProposalCreatorRolesBitmap = 1;
        params.roles[0].canVote = true;
        params.roles[0].distribution.mintToDeployer = true;
        params.roles[0].distribution.additionalWearers = new address[](1);
        params.roles[0].distribution.additionalWearers[0] = voter1;
        params.metadataAdminRoleIndex = type(uint256).max;

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);

        assertEq(IMembershipAuthority(r.membershipAuthority).subjectCount(), 17, "admin plus the maximum 16 roles");
    }

    function testGenesisSeed_permRowsMatchRoleAssignments() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        uint256 openRole = _roleSubject(ROLE_DEFAULT);
        uint256 execRole = _roleSubject(ROLE_EXECUTIVE);

        _assertPerm(auth, openRole, AccessV2PermKeys.QJ_AUTOJOIN, true);
        _assertPerm(auth, openRole, AccessV2PermKeys.PT_MEMBER, true);
        _assertPerm(auth, openRole, AccessV2PermKeys.EDU_MEMBER, true);
        _assertPerm(auth, openRole, AccessV2PermKeys.DD_VOTE, true);
        _assertPerm(auth, openRole, AccessV2PermKeys.DD_CREATE, false);

        _assertPerm(auth, execRole, AccessV2PermKeys.PT_APPROVE, true);
        _assertPerm(auth, execRole, AccessV2PermKeys.EDU_CREATE, true);
        _assertPerm(auth, execRole, AccessV2PermKeys.HV_CREATE, true);
        _assertPerm(auth, execRole, AccessV2PermKeys.DD_CREATE, true);
        _assertPerm(auth, execRole, AccessV2PermKeys.QJ_AUTOJOIN, false);

        // metadataAdminRoleIndex == EXECUTIVE in the fixture.
        _assertPerm(auth, execRole, AccessV2PermKeys.SUBJECT_RENAME, true);
    }

    function testGenesisMemberships_andUnpause() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        assertFalse(auth.paused(), "unpaused at the end of the deploy");
        assertTrue(auth.isMember(_adminSubject(), r.executor), "Executor holds the ADMIN subject");
        assertTrue(auth.isMember(_roleSubject(ROLE_DEFAULT), orgOwner), "founder in the open role");
        assertTrue(auth.isMember(_roleSubject(ROLE_EXECUTIVE), orgOwner), "founder in the titled role");
        // Membership on a deny-default subject only holds because the seed wrote an eligibility source.
        assertEq(uint8(auth.getRule(_roleSubject(ROLE_EXECUTIVE), orgOwner).kind), uint8(AccessV2Types.RuleKind.Grant));
        assertTrue(auth.getRule(_roleSubject(ROLE_EXECUTIVE), orgOwner).delegable, "seeded grants are delegable");
        // Group membership is derived, never seeded.
        assertTrue(auth.isMember(_groupSubject(0), orgOwner), "founder derives the Executives group");
    }

    function testModulesRepointedToAuthority() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        address a = r.membershipAuthority;

        assertEq(QuickJoin(r.quickJoin).membershipAuthority(), a, "quickJoin");
        assertEq(ParticipationToken(r.participationToken).membershipAuthority(), a, "token");
        // TaskManager exposes its pointer through the generic config getter (key 12).
        assertEq(abi.decode(TaskManager(r.taskManager).getLensData(12, ""), (address)), a, "taskManager");
        assertEq(EducationHub(r.educationHub).membershipAuthority(), a, "educationHub");
        assertEq(DirectDemocracyVoting(r.directDemocracyVoting).membershipAuthority(), a, "dd");
        assertEq(HybridVoting(r.hybridVoting).membershipAuthority(), a, "hv");
        // On the Executor the setter repoints `hats` itself.
        assertEq(address(Executor(payable(r.executor)).hats()), a, "executor hats repointed");
    }

    /// @notice A fresh user self-serves into the open role through QuickJoin, which resolves its
    ///         auto-join set from the QJ_AUTOJOIN perm rows rather than a stored hat list.
    function testQuickJoin_autoJoinsThroughAuthority() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        _join(r, voter1, "voter-one");

        assertTrue(auth.isMember(_roleSubject(ROLE_DEFAULT), voter1), "joined the open role");
        assertFalse(auth.isMember(_roleSubject(ROLE_EXECUTIVE), voter1), "not the titled role");
        assertEq(auth.balanceOf(voter1, _roleSubject(ROLE_DEFAULT)), 1, "ERC-1155 view mirrors membership");
    }

    /// @notice The DD electorate resolves through hasPerm(DD_VOTE) and the activation gate, so a
    ///         member who joined before the poll can vote and one who joined after cannot.
    function testDirectDemocracy_voteThroughAuthority() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        DirectDemocracyVoting dd = DirectDemocracyVoting(r.directDemocracyVoting);

        _join(r, voter1, "early");
        vm.warp(block.timestamp + 1);

        vm.prank(orgOwner); // EXECUTIVE holds DD_CREATE
        dd.createProposal(bytes("poll"), bytes32(0), 60, 2, new IExecutor.Call[][](2), new uint256[](0));

        vm.warp(block.timestamp + 1);
        _join(r, voter2, "late");

        uint8[] memory idxs = new uint8[](1);
        uint8[] memory weights = new uint8[](1);
        idxs[0] = 0;
        weights[0] = 100;

        vm.prank(voter1);
        dd.vote(0, idxs, weights);

        vm.prank(voter2);
        vm.expectRevert(VotingErrors.Unauthorized.selector);
        dd.vote(0, idxs, weights);
    }

    /// @notice HybridVoting classes are seeded with subject ids, so the authority arm resolves class
    ///         membership straight from `classesSnapshot` — no `setClassSubject` proposal is needed
    ///         for a new org, and the activation gate still excludes a post-proposal joiner.
    function testHybridVoting_voteThroughAuthority() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        HybridVoting hv = HybridVoting(payable(r.hybridVoting));

        _join(r, voter1, "hv-early");
        vm.warp(block.timestamp + 1);

        vm.prank(orgOwner); // EXECUTIVE holds HV_CREATE
        hv.createProposal(bytes("budget"), bytes32(0), 60, 2, new IExecutor.Call[][](2), new uint256[](0));

        vm.warp(block.timestamp + 1);
        _join(r, voter2, "hv-late");

        uint8[] memory idxs = new uint8[](1);
        uint8[] memory weights = new uint8[](1);
        idxs[0] = 0;
        weights[0] = 100;

        vm.prank(voter1);
        hv.vote(0, idxs, weights);

        // voter2's DEFAULT membership activated after creation, so it carries no class power.
        vm.prank(voter2);
        vm.expectRevert(VotingErrors.Unauthorized.selector);
        hv.vote(0, idxs, weights);
    }

    function testCutoverPassesAtomicPinAndBindingContinuityBallot() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        address reviewed = address(new HybridVoting());
        vm.setEnv("CUTOVER_GOVERNOR", vm.toString(r.hybridVoting));
        vm.setEnv("CUTOVER_CREATOR", vm.toString(orgOwner));
        vm.setEnv("CUTOVER_WITNESSES", string.concat(vm.toString(orgOwner), ",", vm.toString(address(0xB0A2D))));
        vm.setEnv("CUTOVER_IMPL", vm.toString(reviewed));
        vm.setEnv("CUTOVER_IMPL_HASH", vm.toString(reviewed.codehash));
        vm.setEnv("CUTOVER_FACTORY", vm.toString(address(governanceFactory)));
        vm.setEnv("CUTOVER_FACTORY_HASH", vm.toString(address(governanceFactory).codehash));
        vm.setEnv("CUTOVER_AUTHORITY", vm.toString(r.membershipAuthority));
        vm.setEnv("CUTOVER_CLASSES", "0x");
        bytes memory proposal = new RehearseVotingCutover().run();
        assertEq(bytes4(proposal), HybridVoting.createProposal.selector);
        assertEq(HybridVoting(r.hybridVoting).proposalsCount(), 2);
    }

    function testPaymaster_registeredAgainstAdminSubject() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);
        PaymasterHub.OrgConfig memory cfg = paymasterHub.getOrgConfig(ORG_ID);
        assertEq(cfg.adminHatId, _adminSubject(), "hub org admin is the ADMIN subject");
        assertEq(cfg.operatorHatId, _roleSubject(ROLE_EXECUTIVE), "operator subject from the role index");
        assertEq(
            paymasterHub.getTargetType(ORG_ID, r.membershipAuthority),
            ModuleTypes.MEMBERSHIP_AUTHORITY_ID,
            "the authority is type-mapped so its user selectors resolve via the rulebook"
        );
    }

    /// @notice Bootstrap projects mirror their role lists into per-project TM_PERMS rows, and those
    ///         rows inherit (OR with) the org-wide grant instead of shadowing it.
    function testBootstrapProject_seedsPerProjectPermsThatInheritGlobal() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.bootstrap = _bootstrapWithProject();
        params.taskManagerPerms = _globalTaskPerms(ROLE_EXECUTIVE, TaskPerm.EDIT_FULL);

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        bytes32 ctx = bytes32(uint256(1)); // first bootstrap project id is 0; ctx = projectId + 1

        uint256 execMask = auth.hasPerm(orgOwner, AccessV2PermKeys.TM_PERMS, ctx);
        assertEq(
            execMask,
            uint256(TaskPerm.CREATE | TaskPerm.CLAIM | TaskPerm.REVIEW | TaskPerm.ASSIGN | TaskPerm.EDIT_FULL),
            "project row ORs with the global grant"
        );
        assertEq(
            auth.hasPerm(orgOwner, AccessV2PermKeys.TM_PERMS, bytes32(0)),
            uint256(TaskPerm.EDIT_FULL),
            "the global row itself is unchanged"
        );
    }

    /// @notice A role with no lists in the project config gets NO project row — the row builder
    ///         shrinks its arrays, so a skipped role must not leave a zero-subject entry behind.
    function testBootstrapProject_skipsRolesWithNoProjectPermissions() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.bootstrap = _bootstrapWithExecutiveOnlyProject();

        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);

        bytes32 ctx = bytes32(uint256(1));
        assertEq(
            auth.getPerm(_roleSubject(ROLE_DEFAULT), AccessV2PermKeys.TM_PERMS, ctx),
            0,
            "the un-listed role has no project row"
        );
        assertEq(
            auth.getPerm(_roleSubject(ROLE_EXECUTIVE), AccessV2PermKeys.TM_PERMS, ctx) & AccessV2PermKeys.VALUE_MASK,
            uint256(TaskPerm.CREATE | TaskPerm.REVIEW),
            "the listed role keeps its exact mask"
        );
    }

    /*──────── validation ────────*/

    function testDeploy_rejectsBitmapAddressingAMissingRole() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roleAssignments.ddVotingRolesBitmap = 1 << 5; // no role 5 exists
        vm.prank(orgOwner);
        vm.expectRevert(OrgDeployer.InvalidRoleConfiguration.selector);
        deployer.deployFullOrg(params);
    }

    function testDeploy_rejectsGroupReferencingAMissingRole() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.groups[0].memberRoleIndices[0] = 9;
        vm.prank(orgOwner);
        vm.expectRevert(OrgDeployer.InvalidRoleConfiguration.selector);
        deployer.deployFullOrg(params);
    }

    function testDeploy_rejectsMoreRolesThanThePermFanoutCap() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roles = new RoleConfigStructs.RoleConfig[](17);
        for (uint256 i; i < 17; ++i) {
            params.roles[i] = _role("R", false, false, 0);
        }
        params.groups = new RoleConfigStructs.GroupConfig[](0);
        params.roleAssignments = _emptyRoleAssignments();
        params.metadataAdminRoleIndex = type(uint256).max;
        vm.prank(orgOwner);
        vm.expectRevert(OrgDeployer.InvalidRoleConfiguration.selector);
        deployer.deployFullOrg(params);
    }

    /// @notice A closed role in the QuickJoin bitmap deploys fine but bricks every join, so the
    ///         deployer rejects the pairing up front instead of letting it reach runtime.
    function testDeploy_rejectsClosedRoleInTheQuickJoinBitmap() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.roleAssignments.quickJoinRolesBitmap = 1 << ROLE_EXECUTIVE; // EXECUTIVE is deny-by-default
        vm.prank(orgOwner);
        vm.expectRevert(abi.encodeWithSelector(OrgDeployer.QuickJoinRoleNotOpen.selector, ROLE_EXECUTIVE));
        deployer.deployFullOrg(params);
    }

    /// @notice Duplicate group members used to surface as an opaque SubjectExists from inside the
    ///         authority's constructor.
    function testDeploy_rejectsDuplicateGroupMemberRole() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        uint256[] memory members = new uint256[](2);
        members[0] = ROLE_EXECUTIVE;
        members[1] = ROLE_EXECUTIVE;
        params.groups[0].memberRoleIndices = members;
        vm.prank(orgOwner);
        vm.expectRevert(abi.encodeWithSelector(OrgDeployer.DuplicateGroupMemberRole.selector, 0, ROLE_EXECUTIVE));
        deployer.deployFullOrg(params);
    }

    /// @notice A cap below the genesis wearer count used to surface as SubjectFull from inside the
    ///         authority's constructor.
    function testDeploy_rejectsRoleCapBelowItsGenesisSeed() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        address[] memory extra = new address[](2);
        extra[0] = voter1;
        extra[1] = voter2;
        params.roles[ROLE_EXECUTIVE].distribution.additionalWearers = extra; // + mintToDeployer = 3
        params.roles[ROLE_EXECUTIVE].maxMembers = 2;
        vm.prank(orgOwner);
        vm.expectRevert(abi.encodeWithSelector(OrgDeployer.RoleCapacityBelowGenesisSeed.selector, ROLE_EXECUTIVE, 2, 3));
        deployer.deployFullOrg(params);
    }

    /// @notice A cap exactly equal to the seed is fine — the check must not be off by one.
    function testDeploy_allowsRoleCapExactlyMatchingItsGenesisSeed() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        address[] memory extra = new address[](2);
        extra[0] = voter1;
        extra[1] = voter2;
        params.roles[ROLE_EXECUTIVE].distribution.additionalWearers = extra;
        params.roles[ROLE_EXECUTIVE].maxMembers = 3;
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrg(params);
        assertTrue(
            IMembershipAuthority(r.membershipAuthority).isMember(_roleSubject(ROLE_EXECUTIVE), voter2),
            "the last seeded wearer still lands"
        );
    }

    function testDeploy_rejectsDuplicateOrgId() public {
        _deployDefaultOrg(ORG_ID);
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        vm.prank(orgOwner);
        vm.expectRevert(OrgDeployer.OrgExistsMismatch.selector);
        deployer.deployFullOrg(params);
    }

    /// @notice END-TO-END fresh-chain read path: with the hub pointed at the AuthorityRouter (exactly
    ///         what MainDeploy / DeployInfrastructure now wire), a deployer-produced org's ADMIN
    ///         authority subject resolves and its wearer can drive the hub's onlyOrgAdmin surface.
    /// @dev Regression for the genesis gap where the scripts left `hub.hats` on real Hats: new-style
    ///      subject ids (< 2^224) resolve to balance 0 there, so every onlyOrgAdmin call — setPause,
    ///      setOperatorHat, withdrawOrgDeposit (which has NO poaManager bypass) — reverted forever.
    function testPaymaster_orgAdminResolvesThroughTheRouter() public {
        OrgDeployer.DeploymentResult memory r = _deployDefaultOrg(ORG_ID);

        // Before the repoint the hub reads a plain Hats surface, so the ADMIN subject has no wearer.
        vm.prank(r.executor);
        vm.expectRevert(PaymasterHubErrors.NotAdmin.selector);
        paymasterHub.setPause(ORG_ID, true);

        AuthorityRouter router = _deployAuthorityRouter();
        vm.prank(address(poaManager));
        paymasterHub.setHats(address(router));

        // The router classifies the new-style id structurally and self-routes it to the org authority.
        assertTrue(router.isWearerOfHat(r.executor, _adminSubject()), "router resolves the ADMIN subject");
        assertEq(paymasterHub.HATS(), address(router), "hub reads through the router");

        // The admin-subject wearer now drives the hub's org-admin surface for real.
        vm.prank(r.executor);
        paymasterHub.setPause(ORG_ID, true);
        assertTrue(paymasterHub.getOrgConfig(ORG_ID).paused, "org paused by the ADMIN-subject wearer");

        uint256 openRoleSubject = _roleSubject(ROLE_DEFAULT);
        vm.prank(r.executor);
        paymasterHub.setOperatorHat(ORG_ID, openRoleSubject);
        assertEq(paymasterHub.getOrgConfig(ORG_ID).operatorHatId, openRoleSubject, "operator subject repointed");

        // A stranger is still rejected — the router does not widen the gate.
        vm.prank(address(0xDEAD));
        vm.expectRevert(PaymasterHubErrors.NotAdmin.selector);
        paymasterHub.setPause(ORG_ID, false);
    }

    /// @notice The same router makes OrgRegistry's direct metadata-admin edit path resolve for a
    ///         new-style org — `updateOrgMetaAsAdmin` reads the seeded metadata-admin SUBJECT, which
    ///         real Hats can never resolve.
    function testOrgRegistry_metadataAdminResolvesThroughTheRouter() public {
        _deployDefaultOrg(ORG_ID);

        // The deployer seeds the metadata-admin hat from `metadataAdminRoleIndex` (EXECUTIVE here).
        assertEq(orgRegistry.getOrgMetadataAdminHat(ORG_ID), _roleSubject(ROLE_EXECUTIVE), "metadata admin subject");

        vm.prank(orgOwner);
        vm.expectRevert(NotOrgMetadataAdmin.selector);
        orgRegistry.updateOrgMetaAsAdmin(ORG_ID, "Renamed DAO", bytes32(uint256(1)));

        AuthorityRouter router = _deployAuthorityRouter();
        vm.prank(address(poaManager));
        orgRegistry.setHats(address(router));
        assertEq(orgRegistry.getHats(), address(router), "registry repointed by the PoaManager");

        vm.prank(orgOwner);
        orgRegistry.updateOrgMetaAsAdmin(ORG_ID, "Renamed DAO", bytes32(uint256(1)));

        vm.prank(address(0xDEAD));
        vm.expectRevert(NotOrgMetadataAdmin.selector);
        orgRegistry.updateOrgMetaAsAdmin(ORG_ID, "Hijacked", bytes32(uint256(2)));
    }

    /// @notice OrgRegistry's repoint setter is gated: neither a stranger nor a zero address gets in.
    ///         The PoaManager arm is resolved from this proxy's beacon owner, which is how the
    ///         live-chain ceremony reaches it (Hub/Satellite adminCall -> PoaManager -> registry).
    function testOrgRegistry_setHatsIsGated() public {
        vm.prank(address(0xDEAD));
        vm.expectRevert(NotRegistryAdmin.selector);
        orgRegistry.setHats(address(mockHats));

        vm.prank(address(poaManager));
        vm.expectRevert(InvalidParam.selector);
        orgRegistry.setHats(address(0));

        // The registry owner (the OrgDeployer, post-genesis) is the other arm.
        vm.prank(address(deployer));
        orgRegistry.setHats(address(mockHats));
        assertEq(orgRegistry.getHats(), address(mockHats), "owner can repoint too");
    }

    /*════════════════════ Argus II: closed research cooperative ════════════════════*/

    /// @notice Exercise the actual fresh org deployer / authority / governor / executor / task
    ///         manager / token sequence with three independent agent identities, rather than
    ///         pranking the Executor to stand in for a collective governance decision.
    /// @dev Models test identities and non-financial PT awards only: no real wallet keys, no
    ///      paymaster funding, no ERC20 bounties, no simulated compute economy.
    function testArgusII_closedCooperativeGovernedProjectAndIndependentReview() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents, uint256 seat) = _argusFreshOrg();
        TaskManager tm = TaskManager(r.taskManager);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        ParticipationToken pt = ParticipationToken(r.participationToken);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);
        Executor executor = Executor(payable(r.executor));
        address outsider = makeAddr("uninvited outsider");

        assertEq(executor.owner(), address(0), "no privileged founder");
        assertEq(executor.allowedCaller(), address(hv));
        assertFalse(auth.isMember(seat, orgOwner));
        for (uint256 i; i < agents.length; ++i) {
            assertTrue(auth.isMember(seat, agents[i]));
            assertEq(auth.hasPerm(agents[i], AccessV2PermKeys.TM_PERMS, bytes32(0)), 7);
            assertEq(pt.balanceOf(agents[i]), 0);
        }
        assertEq(hv.quorum(), 2);
        assertEq(hv.thresholdPct(), 51);
        assertEq(hv.getClasses()[0].hatIds[0], seat);
        assertEq(hv.getClasses()[0].slicePct, 100);

        // Registering a username and calling QuickJoin do not let a stranger enter the closed role.
        _join(r, outsider, "argus-outsider");
        assertFalse(auth.isMember(seat, outsider));
        assertFalse(auth.eligible(seat, outsider));

        // Genesis issuance is off, not preloaded with fake rewards or compute balances.
        (uint256 epochCap, uint256 awardCap,) = pt.issuanceLimits();
        assertEq(epochCap, 0);
        assertEq(awardCap, 0);

        TaskManager.BootstrapProjectConfig memory project = _argusProject(new address[](0));
        // No role has the project-creator bypass. The closed group must vote to create a project.
        vm.expectRevert(TaskManager.NotCreator.selector);
        vm.prank(agents[0]);
        tm.createProject(project);

        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](2);
        batches[0][0] = IExecutor.Call(address(pt), 0, abi.encodeCall(pt.setIssuanceLimits, (10 ether, 2 ether)));
        batches[0][1] = _argusProjectCall(r, project, bytes32(0)); // ID zero is a valid project.
        batches[1] = new IExecutor.Call[](0); // Explicit no-action/reject option.

        vm.expectRevert(VotingErrors.Unauthorized.selector);
        vm.prank(outsider);
        hv.createProposal("research project", bytes32(0), 10, 2, batches, new uint256[](0));

        uint256 proposal = _argusPropose(hv, agents[0], batches);
        vm.expectRevert(VotingErrors.VotingOpen.selector);
        hv.announceWinner(proposal);

        vm.expectRevert(VotingErrors.Unauthorized.selector);
        vm.prank(orgOwner);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.prank(agents[0]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.expectRevert(VotingErrors.AlreadyVoted.selector);
        vm.prank(agents[0]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.prank(agents[1]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.prank(agents[2]);
        hv.vote(proposal, _argusOption(1), _argusOption(100));

        // Count actual execution, not merely a valid winning option: Executor v7 checkedCall must
        // accept the new project's returned ID, then the project state and reward limits must agree.
        _argusFinalize(hv, proposal);
        (uint128 cap, uint128 spent, bool exists) =
            abi.decode(tm.getLensData(2, abi.encode(bytes32(0))), (uint128, uint128, bool));
        assertTrue(exists);
        assertEq(cap, 3 ether);
        assertEq(spent, 0);
        (epochCap, awardCap,) = pt.issuanceLimits();
        assertEq(epochCap, 10 ether);
        assertEq(awardCap, 2 ether);
        vm.expectRevert(VotingErrors.AlreadyExecuted.selector);
        hv.announceWinner(proposal);

        vm.expectRevert(TaskManager.Unauthorized.selector);
        vm.prank(agents[0]);
        tm.setConfig(TaskManager.ConfigKey.PROJECT_CAP, abi.encode(bytes32(0), uint256(100 ether)));
        vm.expectRevert(TaskManager.Unauthorized.selector);
        vm.prank(outsider);
        _argusTask(tm, 1 ether);

        // Agent A creates, Agent B claims and submits, Agent C reviews. Task IDs start from zero.
        vm.prank(agents[0]);
        _argusTask(tm, 1 ether);
        vm.prank(agents[1]);
        tm.claimTask(0);
        assertEq(uint8(_argusTaskState(tm, 0).status), uint8(TaskManager.Status.CLAIMED));
        assertEq(_argusTaskState(tm, 0).claimer, agents[1]);
        vm.prank(agents[1]);
        tm.submitTask(0, keccak256("local artifact digest"));
        assertEq(uint8(_argusTaskState(tm, 0).status), uint8(TaskManager.Status.SUBMITTED));
        vm.expectRevert(TaskManager.SelfReviewNotAllowed.selector);
        vm.prank(agents[1]);
        tm.completeTask(0);
        vm.expectRevert(TaskManager.Unauthorized.selector);
        vm.prank(orgOwner);
        tm.completeTask(0);
        vm.prank(agents[2]);
        tm.rejectTask(0, keccak256("review feedback"));
        assertEq(uint8(_argusTaskState(tm, 0).status), uint8(TaskManager.Status.CLAIMED));
        vm.prank(agents[1]);
        tm.submitTask(0, keccak256("revised local artifact digest"));
        vm.prank(agents[2]);
        tm.completeTask(0);
        assertEq(uint8(_argusTaskState(tm, 0).status), uint8(TaskManager.Status.COMPLETED));
        assertEq(pt.balanceOf(agents[1]), 1 ether);
        assertEq(pt.balanceOf(agents[0]), 0);
        assertEq(pt.balanceOf(agents[2]), 0);
        assertEq(pt.totalSupply(), 1 ether);
        vm.expectRevert(TaskManager.BadStatus.selector);
        vm.prank(agents[2]);
        tm.completeTask(0);
    }

    /// @notice A winning vote does not mean successful execution. A raw bytes32-returning call
    ///         (first project ID 0) must roll back the entire batch; no reward or project state
    ///         may change. This is an operator/integration regression, not a new execution ABI.
    function testArgusII_rawProjectCallFailsAtomicallyAndCanRetry() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents,) = _argusFreshOrg();
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        ParticipationToken pt = ParticipationToken(r.participationToken);
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](2);
        batches[0][0] = IExecutor.Call(address(pt), 0, abi.encodeCall(pt.setIssuanceLimits, (10 ether, 2 ether)));
        batches[0][1] =
            IExecutor.Call(address(tm), 0, abi.encodeCall(tm.createProject, (_argusProject(new address[](0)))));
        batches[1] = new IExecutor.Call[](0);
        uint256 proposal = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));
        (uint256 epochCap, uint256 awardCap,) = pt.issuanceLimits();
        assertEq(epochCap, 0, "failed batch rolled issuance back");
        assertEq(awardCap, 0);

        // Failed execution was not permanently consumed (but the calldata is immutable). The
        // operator should repropose with checkedCall rather than repeatedly retry unchanged data.
        (, bool valid) = hv.announceWinner(proposal);
        assertTrue(valid);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));
    }

    /// @notice A single voter cannot launch a project, and even a multivoter project has no
    ///         positive PT awards until the organization deliberately authorizes issuance.
    function testArgusII_quorumAndIssuanceGate() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents,) = _argusFreshOrg();
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        ParticipationToken pt = ParticipationToken(r.participationToken);
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = _argusProjectCall(r, _argusProject(new address[](0)), bytes32(0));
        batches[1] = new IExecutor.Call[](0);
        uint256 proposal = _argusPropose(hv, agents[0], batches);
        vm.prank(agents[0]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.warp(hv.proposalEndTimestamp(proposal) + 1);
        (, bool valid) = hv.announceWinner(proposal);
        assertFalse(valid);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));

        proposal = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);
        (, uint128 spent, bool exists) = abi.decode(tm.getLensData(2, abi.encode(bytes32(0))), (uint128, uint128, bool));
        assertTrue(exists);
        assertEq(spent, 0);
        vm.expectRevert(BudgetLib.BudgetExceeded.selector);
        vm.prank(agents[0]);
        _argusTask(tm, 1 ether);
        vm.prank(agents[0]);
        vm.expectRevert();
        pt.setIssuanceLimits(10 ether, 2 ether);

        batches[0][0] = IExecutor.Call(address(pt), 0, abi.encodeCall(pt.setIssuanceLimits, (10 ether, 2 ether)));
        proposal = _argusPropose(hv, agents[1], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);
        vm.prank(agents[0]);
        _argusTask(tm, 1 ether);
        assertEq(uint8(_argusTaskState(tm, 0).status), uint8(TaskManager.Status.UNCLAIMED));
        assertEq(pt.totalSupply(), 0, "creating a task is not issuing PT");
    }

    /// @notice Explicit address-scoped PM authority is distinct from MembershipAuthority role
    ///         membership; it survives a role renunciation until governance revokes it too.
    ///         Argus II's normal config avoids granting that separate authority.
    function testArgusII_explicitManagerAuthorityNeedsExplicitRemoval() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents, uint256 seat) = _argusFreshOrg();
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        ParticipationToken pt = ParticipationToken(r.participationToken);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);
        address[] memory managers = new address[](1);
        managers[0] = agents[2];
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](2);
        batches[0][0] = IExecutor.Call(address(pt), 0, abi.encodeCall(pt.setIssuanceLimits, (10 ether, 2 ether)));
        batches[0][1] = _argusProjectCall(r, _argusProject(managers), bytes32(0));
        batches[1] = new IExecutor.Call[](0);
        uint256 proposal = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);

        vm.prank(agents[2]);
        _argusTask(tm, 1 ether);
        vm.prank(agents[2]);
        tm.claimTask(0);
        vm.prank(agents[2]);
        tm.submitTask(0, keccak256("manager artifact"));
        vm.expectRevert(TaskManager.SelfReviewNotAllowed.selector);
        vm.prank(agents[2]);
        tm.completeTask(0);

        // A role renunciation removes ordinary TM_PERMS, not the independent PM entry.
        vm.prank(agents[2]);
        auth.renounce(seat);
        assertFalse(auth.isMember(seat, agents[2]));
        assertEq(auth.hasPerm(agents[2], AccessV2PermKeys.TM_PERMS, bytes32(0)), 0);
        vm.prank(agents[2]);
        _argusTask(tm, 1 ether);
        vm.prank(agents[0]);
        tm.completeTask(0);

        // Revoke explicit manager as well, through the remaining two voters' governance.
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = IExecutor.Call(
            address(tm),
            0,
            abi.encodeCall(
                tm.setConfig, (TaskManager.ConfigKey.PROJECT_MANAGER, abi.encode(bytes32(0), agents[2], false))
            )
        );
        proposal = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);
        vm.expectRevert(TaskManager.Unauthorized.selector);
        vm.prank(agents[2]);
        _argusTask(tm, 1 ether);
    }

    /// @notice Admission needs two independent existing voters and an explicit claim, and a
    ///         policy changes invalidate stale binding ballots; a late applicant cannot pack an existing one.
    function testArgusII_admissionRevocationAndBallotRevision() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents, uint256 seat) = _argusFreshOrg();
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        address applicant = makeAddr("future argus researcher");
        vm.expectRevert(IMembershipAuthority.NotClaimable.selector);
        vm.prank(applicant);
        auth.claim(seat);
        vm.prank(agents[0]);
        auth.vouch(seat, applicant);
        assertFalse(auth.eligible(seat, applicant));
        vm.expectRevert(IMembershipAuthority.AlreadyVouched.selector);
        vm.prank(agents[0]);
        auth.vouch(seat, applicant);
        vm.expectRevert(IMembershipAuthority.CannotVouchForSelf.selector);
        vm.prank(applicant);
        auth.vouch(seat, applicant);
        vm.expectRevert(IMembershipAuthority.NotClaimable.selector);
        vm.prank(applicant);
        auth.claim(seat);

        // Start a binding ballot under the existing three seats.
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = _argusProjectCall(r, _argusProject(new address[](0)), bytes32(0));
        batches[1] = new IExecutor.Call[](0);
        uint256 proposal = _argusPropose(hv, agents[0], batches);
        vm.prank(agents[0]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));

        vm.prank(agents[1]);
        auth.vouch(seat, applicant);
        assertTrue(auth.eligible(seat, applicant));
        assertFalse(auth.isMember(seat, applicant));
        vm.prank(applicant);
        auth.claim(seat);
        assertTrue(auth.isMember(seat, applicant));
        // Membership activation, unlike eligibility policy revision, does not by itself
        // invalidate the old ballot. Existing voters can vote; a new member cannot pack it.
        vm.expectRevert(VotingErrors.Unauthorized.selector);
        vm.prank(applicant);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.prank(agents[1]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        _argusFinalize(hv, proposal);

        // A later binding ballot can include the new voter. The checked return commits to
        // the next project ID rather than silently accepting a different result.
        batches[0][0] = _argusProjectCall(r, _argusProject(new address[](0)), bytes32(uint256(1)));
        proposal = _argusPropose(hv, agents[0], batches);
        vm.prank(applicant);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        vm.prank(agents[0]);
        hv.vote(proposal, _argusOption(0), _argusOption(100));
        _argusFinalize(hv, proposal);
        (,, bool exists) = abi.decode(tm.getLensData(2, abi.encode(bytes32(uint256(1)))), (uint128, uint128, bool));
        assertTrue(exists);

        // Losing a qualifying vouch removes ordinary role-derived privileges. The experiment
        // does not auto-grant address-scoped project managers, which are tracked separately.
        vm.prank(agents[1]);
        auth.revokeVouch(seat, applicant);
        assertFalse(auth.isMember(seat, applicant));
        assertEq(auth.hasPerm(applicant, AccessV2PermKeys.TM_PERMS, bytes32(0)), 0);
        vm.expectRevert(TaskManager.Unauthorized.selector);
        vm.prank(applicant);
        _argusTask(tm, 1 ether);

        // A governance-approved change to the eligibility policy does invalidate other
        // outstanding binding proposals under the old subject policy revision.
        batches[0][0] = _argusProjectCall(r, _argusProject(new address[](0)), bytes32(uint256(2)));
        uint256 stale = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, stale, agents);
        batches[0][0] =
            IExecutor.Call(address(auth), 0, abi.encodeCall(auth.configureVouchAttestor, (seat, uint32(3), seat)));
        proposal = _argusPropose(hv, agents[1], batches);
        _argusVoteYes(hv, proposal, agents);
        _argusFinalize(hv, proposal);
        vm.expectRevert(VotingErrors.ElectorateChanged.selector);
        hv.announceWinner(stale);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(uint256(2))));
    }

    /// @notice A real majority can amend Poa's own quorum and admission policy.
    ///         After expansion, quorum of a majority plus 51% of cast votes is not
    ///         a majority of all members. Permissionless finalization can execute
    ///         a two-approval ballot despite the off-chain Argus workflow refusing it.
    function testArgusII_fourSeatsCastDenominatorDiffers() public {
        _argusCastDenominatorMismatch(4);
    }

    function testArgusII_fiveSeatsCastDenominatorDiffers() public {
        _argusCastDenominatorMismatch(5);
    }

    /// @notice Full turnout with a real third (non-executing) abstention option is
    ///         one possible policy, not an automatic configuration change. It
    ///         denies minority approvals, deliberately sacrifices liveness if
    ///         anyone is absent, and admits a strict majority with explicit abstentions.
    function testArgusII_fourSeatsFullTurnoutAlternative() public {
        _argusFullTurnoutAlternative(4);
    }

    function testArgusII_fiveSeatsFullTurnoutAlternative() public {
        _argusFullTurnoutAlternative(5);
    }

    /// @notice The four-seat all-in binary rule has a candidate exact threshold
    ///         (67%, quorum three). Do not choose it automatically.
    function testArgusII_fourSeatsBinaryThresholdAlternative() public {
        _argusBinaryReformAlternative(4);
    }

    /// @notice Five seats cannot express every all-in whole-electorate outcome
    ///         using one global cast-percent threshold and a fixed quorum; quorum
    ///         four is a safe but potentially less live alternative.
    function testArgusII_fiveSeatsBinaryQuorumAlternative() public {
        _argusBinaryReformAlternative(5);
    }

    function _argusBinaryReformAlternative(uint256 count) internal {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents) = _argusExpanded(count);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        IExecutor.Call[][] memory reformBatch = new IExecutor.Call[][](2);
        reformBatch[0] = new IExecutor.Call[](1);
        reformBatch[0][0] = IExecutor.Call(
            address(hv),
            0,
            count == 4
                ? abi.encodeCall(hv.setConfig, (HybridVoting.ConfigKey.THRESHOLD, abi.encode(uint8(67))))
                : abi.encodeCall(hv.setConfig, (HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(4))))
        );
        reformBatch[1] = new IExecutor.Call[](0);
        uint256 id = _argusPropose(hv, agents[0], reformBatch);
        for (uint256 i; i < count; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(i < 3 ? 0 : 1), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, true, 1);
        assertEq(hv.thresholdPct(), count == 4 ? 67 : 51);
        assertEq(hv.quorum(), count == 4 ? 3 : 4);

        IExecutor.Call[][] memory batches = _argusReformProjectBatches(r, 2);
        id = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, id, agents);
        vm.prank(agents[2]);
        hv.vote(id, _argusOption(1), _argusOption(100));
        _argusAssertAnnouncement(hv, id, false, 0);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));

        // Three approving votes with every other seat absent, the case that
        // distinguishes the five-seat higher-quorum rule's liveness tradeoff.
        id = _argusPropose(hv, agents[0], batches);
        for (uint256 i; i < 3; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(0), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, count == 4, count == 4 ? 1 : 0);
        if (count == 5) {
            vm.expectRevert(TaskManager.NotFound.selector);
            tm.getLensData(2, abi.encode(bytes32(0)));
            id = _argusPropose(hv, agents[0], batches);
            for (uint256 i; i < 4; ++i) {
                vm.prank(agents[i]);
                hv.vote(id, _argusOption(i < 3 ? 0 : 1), _argusOption(100));
            }
            _argusAssertAnnouncement(hv, id, true, 1);
        }
        (,, bool exists) = abi.decode(tm.getLensData(2, abi.encode(bytes32(0))), (uint128, uint128, bool));
        assertTrue(exists);
    }

    /// @notice Vouched and seeded seats have different revocation semantics.
    ///         A collective, non-delegable eligibility-rule ratification can give
    ///         an already accepted applicant equal retention status without PM
    ///         delegation or changing its task/vote permissions.
    function testArgusII_vouchedSeatRatification() public {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents) = _argusExpanded(4);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        uint256 seat = orgRegistry.getRoleHat(keccak256("ARGUS-II-LOCAL"), 0);
        address applicant = agents[3];

        // Initial vouched-only membership lapses on unilateral revocation.
        vm.prank(agents[0]);
        auth.revokeVouch(seat, applicant);
        assertFalse(auth.isMember(seat, applicant));
        assertEq(auth.hasPerm(applicant, AccessV2PermKeys.TM_PERMS, bytes32(0)), 0);
        vm.prank(agents[0]);
        auth.vouch(seat, applicant);
        assertTrue(auth.eligible(seat, applicant));
        vm.prank(applicant);
        auth.claim(seat);
        vm.warp(block.timestamp + 1);
        (bool accepted,, uint64 acceptedAt, AccessV2Types.RuleKind kind) = auth.getStatus(seat, applicant);
        assertTrue(accepted);
        assertEq(uint8(kind), uint8(AccessV2Types.RuleKind.None));

        // All three other seats approve; applicant abstains. Use an atomic state
        // postcondition, not an opaque return or a blind grant to an existing seat.
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](2);
        batches[0][0] = IExecutor.Call(
            address(auth), 0, abi.encodeCall(auth.setRule, (seat, applicant, AccessV2Types.RuleKind.Grant, false))
        );
        batches[0][1] = IExecutor.Call(
            r.executor,
            0,
            abi.encodeCall(
                Executor.assertState,
                (
                    address(auth),
                    abi.encodeCall(auth.getStatus, (seat, applicant)),
                    keccak256(abi.encode(true, true, acceptedAt, AccessV2Types.RuleKind.Grant))
                )
            )
        );
        batches[1] = new IExecutor.Call[](0);
        uint256 id = _argusPropose(hv, agents[0], batches);
        for (uint256 i; i < 3; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(0), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, true, 2);
        for (uint256 i; i < 3; ++i) {
            vm.prank(agents[i]);
            auth.revokeVouch(seat, applicant);
        }
        assertEq(auth.vouchCount(seat, applicant), 0);
        assertTrue(auth.isMember(seat, applicant));
        assertEq(auth.hasPerm(applicant, AccessV2PermKeys.TM_PERMS, bytes32(0)), 7);

        // A unilateral direct removal is still unauthorized. The ordinary
        // collective process can remove/ban the same seat; fairness policy must
        // specify evidence and rights to respond, not automate expulsions.
        vm.expectRevert();
        vm.prank(agents[0]);
        auth.remove(seat, applicant, true);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = IExecutor.Call(address(auth), 0, abi.encodeCall(auth.remove, (seat, applicant, true)));
        id = _argusPropose(hv, agents[0], batches);
        for (uint256 i; i < 3; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(0), _argusOption(100));
        }
        vm.prank(applicant);
        hv.vote(id, _argusOption(1), _argusOption(100));
        _argusAssertAnnouncement(hv, id, true, 1);
        assertFalse(auth.isMember(seat, applicant));
        assertEq(auth.hasPerm(applicant, AccessV2PermKeys.TM_PERMS, bytes32(0)), 0);
    }

    function _argusExpanded(uint256 count)
        internal
        returns (OrgDeployer.DeploymentResult memory r, address[] memory agents)
    {
        address[] memory founders;
        uint256 seat;
        (r, founders, seat) = _argusFreshOrg();
        HybridVoting hv = HybridVoting(r.hybridVoting);
        IMembershipAuthority auth = IMembershipAuthority(r.membershipAuthority);
        assertEq(hv.quorum(), 2);
        (uint32 vouchQuorum,,) = auth.vouchConfig(seat);
        assertEq(vouchQuorum, 2);

        // Neither the founder nor an ordinary role member can change these settings directly.
        vm.expectRevert();
        vm.prank(founders[0]);
        hv.setConfig(HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(3)));
        vm.expectRevert();
        vm.prank(orgOwner);
        auth.configureVouchAttestor(seat, 3, seat);

        // Two approvals, one dissent; both typed void-return authority changes are
        // executed in one winning batch by the existing governance Executor.
        IExecutor.Call[][] memory batches = new IExecutor.Call[][](2);
        batches[0] = new IExecutor.Call[](2);
        batches[0][0] = IExecutor.Call(
            address(hv), 0, abi.encodeCall(hv.setConfig, (HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(3))))
        );
        batches[0][1] =
            IExecutor.Call(address(auth), 0, abi.encodeCall(auth.configureVouchAttestor, (seat, uint32(3), seat)));
        batches[1] = new IExecutor.Call[](0);
        uint256 reform = _argusPropose(hv, founders[0], batches);
        _argusVoteYes(hv, reform, founders);
        vm.prank(founders[2]);
        hv.vote(reform, _argusOption(1), _argusOption(100));
        _argusAssertAnnouncement(hv, reform, true, 2);
        assertEq(hv.quorum(), 3);
        (vouchQuorum,,) = auth.vouchConfig(seat);
        assertEq(vouchQuorum, 3);

        agents = new address[](count);
        for (uint256 i; i < 3; ++i) {
            agents[i] = founders[i];
        }
        for (uint256 i = 3; i < count; ++i) {
            address applicant = makeAddr(string.concat("argus-expansion-", vm.toString(i)));
            vm.prank(founders[0]);
            auth.vouch(seat, applicant);
            vm.prank(founders[1]);
            auth.vouch(seat, applicant);
            assertFalse(auth.eligible(seat, applicant));
            vm.expectRevert(IMembershipAuthority.NotClaimable.selector);
            vm.prank(applicant);
            auth.claim(seat);
            vm.prank(founders[2]);
            auth.vouch(seat, applicant);
            assertTrue(auth.eligible(seat, applicant));
            assertFalse(auth.isMember(seat, applicant));
            vm.prank(applicant);
            auth.claim(seat);
            assertTrue(auth.isMember(seat, applicant));
            agents[i] = applicant;
        }
        assertEq(auth.memberCount(seat), count);
        assertFalse(auth.isMember(seat, orgOwner));
        vm.warp(block.timestamp + 1);
    }

    function _argusCastDenominatorMismatch(uint256 count) internal {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents) = _argusExpanded(count);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        IExecutor.Call[][] memory batches = _argusReformProjectBatches(r, 2);
        uint256 id = _argusPropose(hv, agents[0], batches);
        _argusVoteYes(hv, id, agents);
        vm.prank(agents[2]);
        hv.vote(id, _argusOption(1), _argusOption(100));
        // Remaining seats abstain by NOT submitting ballots, as currently mapped by Argus.
        assertFalse(2 > count / 2, "not a strict majority of the entire electorate");
        _argusAssertAnnouncement(hv, id, true, 1);
        (,, bool exists) = abi.decode(tm.getLensData(2, abi.encode(bytes32(0))), (uint128, uint128, bool));
        assertTrue(exists, "minority approval actually executed the checked project call");
    }

    function _argusFullTurnoutAlternative(uint256 count) internal {
        (OrgDeployer.DeploymentResult memory r, address[] memory agents) = _argusExpanded(count);
        HybridVoting hv = HybridVoting(r.hybridVoting);
        TaskManager tm = TaskManager(r.taskManager);
        IExecutor.Call[][] memory reformBatch = new IExecutor.Call[][](2);
        reformBatch[0] = new IExecutor.Call[](1);
        reformBatch[0][0] = IExecutor.Call(
            address(hv), 0, abi.encodeCall(hv.setConfig, (HybridVoting.ConfigKey.QUORUM, abi.encode(uint32(count))))
        );
        reformBatch[1] = new IExecutor.Call[](0);
        uint256 id = _argusPropose(hv, agents[0], reformBatch);
        uint256 majority = count / 2 + 1;
        for (uint256 i; i < count; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(i < majority ? 0 : 1), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, true, 1);
        assertEq(hv.quorum(), count);

        IExecutor.Call[][] memory batches = _argusReformProjectBatches(r, 3);
        // Option 0 = approve (only executable batch); 1 = reject; 2 = abstain.
        // This is an explicit ballot of equal weight, not skipping vote().
        id = _argusProposeThree(hv, agents[0], batches);
        for (uint256 i; i < count; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(i < 2 ? 0 : i == 2 ? 1 : 2), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, false, 0);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));

        // Even a strict approval majority cannot execute if any member is absent:
        // full-participation alternative trades liveness for the whole-seat guarantee.
        id = _argusProposeThree(hv, agents[0], batches);
        for (uint256 i; i < count - 1; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(i < majority ? 0 : 2), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, false, 0);
        vm.expectRevert(TaskManager.NotFound.selector);
        tm.getLensData(2, abi.encode(bytes32(0)));

        id = _argusProposeThree(hv, agents[0], batches);
        for (uint256 i; i < count; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(i < majority ? 0 : 2), _argusOption(100));
        }
        _argusAssertAnnouncement(hv, id, true, 1);
        (,, bool exists) = abi.decode(tm.getLensData(2, abi.encode(bytes32(0))), (uint128, uint128, bool));
        assertTrue(exists);
    }

    function _argusReformProjectBatches(OrgDeployer.DeploymentResult memory r, uint256 options)
        internal
        pure
        returns (IExecutor.Call[][] memory batches)
    {
        batches = new IExecutor.Call[][](options);
        batches[0] = new IExecutor.Call[](1);
        batches[0][0] = _argusProjectCall(r, _argusProject(new address[](0)), bytes32(0));
        for (uint256 i = 1; i < options; ++i) {
            batches[i] = new IExecutor.Call[](0);
        }
    }

    function _argusProposeThree(HybridVoting hv, address proposer, IExecutor.Call[][] memory batches)
        internal
        returns (uint256 id)
    {
        id = hv.proposalsCount();
        vm.prank(proposer);
        hv.createProposal("Argus II full turnout", bytes32(0), 10, 3, batches, new uint256[](0));
    }

    function _argusAssertAnnouncement(HybridVoting hv, uint256 id, bool expectedValid, uint256 expectedCalls) internal {
        vm.warp(hv.proposalEndTimestamp(id) + 1);
        vm.recordLogs();
        // A nonmember can finalize after closing; outside invariant matters even
        // when a particular Argus signer refuses a mismatching vote outcome.
        vm.prank(address(0xf000));
        (uint256 winner, bool valid) = hv.announceWinner(id);
        assertEq(valid, expectedValid);
        if (expectedValid) assertEq(winner, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 executions;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hv) || logs[i].topics.length == 0) continue;
            assertTrue(logs[i].topics[0] != keccak256("ProposalExecutionFailed(uint256,uint256,bytes)"));
            if (logs[i].topics[0] == keccak256("ProposalExecuted(uint256,uint256,uint256)")) {
                ++executions;
                assertEq(logs[i].topics[1], bytes32(id));
                assertEq(logs[i].topics[2], bytes32(0));
                assertEq(abi.decode(logs[i].data, (uint256)), expectedCalls);
            }
        }
        assertEq(executions, expectedCalls == 0 ? 0 : 1, "canonical ProposalExecuted must match read-back");
    }

    function _argusFreshOrg()
        internal
        returns (OrgDeployer.DeploymentResult memory r, address[] memory agents, uint256 seat)
    {
        agents = new address[](3);
        for (uint256 i; i < agents.length; ++i) {
            // Deterministic Foundry test identities, not real or reusable production credentials.
            string memory name = string.concat("argus-agent-", vm.toString(i + 1));
            agents[i] = makeAddr(name);
            vm.prank(agents[i]);
            UniversalAccountRegistry(accountRegProxy).registerAccount(name);
            assertEq(UniversalAccountRegistry(accountRegProxy).getUsername(agents[i]), name);
        }
        OrgDeployer.DeploymentParams memory p =
            ArgusLocalConfig.paramsFor(keccak256("ARGUS-II-LOCAL"), accountRegProxy, orgOwner, agents);
        vm.prank(orgOwner);
        r = deployer.deployFullOrg(p);
        seat = orgRegistry.getRoleHat(p.orgId, 0);

        // Binding ballots require voter activation strictly BEFORE creation, not merely <=.
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
    }

    function _argusProject(address[] memory managers)
        internal
        pure
        returns (TaskManager.BootstrapProjectConfig memory)
    {
        return TaskManager.BootstrapProjectConfig({
            title: bytes("Inference research"),
            metadataHash: bytes32(0),
            cap: 3 ether,
            managers: managers,
            createHats: new uint256[](0),
            claimHats: new uint256[](0),
            reviewHats: new uint256[](0),
            assignHats: new uint256[](0),
            bountyTokens: new address[](0),
            bountyCaps: new uint256[](0)
        });
    }

    function _argusProjectCall(
        OrgDeployer.DeploymentResult memory r,
        TaskManager.BootstrapProjectConfig memory project,
        bytes32 expectedId
    ) internal pure returns (IExecutor.Call memory) {
        return IExecutor.Call(
            r.executor,
            0,
            abi.encodeCall(
                Executor.checkedCall,
                (r.taskManager, abi.encodeCall(TaskManager.createProject, (project)), keccak256(abi.encode(expectedId)))
            )
        );
    }

    function _argusPropose(HybridVoting hv, address proposer, IExecutor.Call[][] memory batches)
        internal
        returns (uint256 id)
    {
        id = hv.proposalsCount();
        vm.prank(proposer);
        hv.createProposal("Argus II governance", bytes32(0), 10, 2, batches, new uint256[](0));
    }

    function _argusVoteYes(HybridVoting hv, uint256 id, address[] memory agents) internal {
        for (uint256 i; i < 2; ++i) {
            vm.prank(agents[i]);
            hv.vote(id, _argusOption(0), _argusOption(100));
        }
    }

    function _argusFinalize(HybridVoting hv, uint256 id) internal {
        vm.warp(hv.proposalEndTimestamp(id) + 1);
        (uint256 winner, bool valid) = hv.announceWinner(id);
        assertEq(winner, 0);
        assertTrue(valid);
    }

    function _argusOption(uint8 value) internal pure returns (uint8[] memory result) {
        result = new uint8[](1);
        result[0] = value;
    }

    function _argusTask(TaskManager tm, uint256 payout) internal {
        tm.createTask(payout, "review model calibration", bytes32(0), bytes32(0), address(0), 0, false, 0, 60);
    }

    function _argusTaskState(TaskManager tm, uint256 id) internal view returns (TaskManager.Task memory) {
        return abi.decode(tm.getLensData(1, abi.encode(id)), (TaskManager.Task));
    }

    /*══════════════════════════════════════ HELPERS ══════════════════════════════════════*/

    /// @dev The chain-wide Access-v2 read surface, wired exactly as the deploy scripts wire it.
    function _deployAuthorityRouter() internal returns (AuthorityRouter) {
        return AuthorityRouter(
            address(
                new ERC1967Proxy(
                    address(new AuthorityRouter()),
                    abi.encodeCall(
                        AuthorityRouter.initialize,
                        (address(mockHats), address(orgRegistry), address(paymasterHub), poaAdmin)
                    )
                )
            )
        );
    }

    function _adminSubject() internal view returns (uint256) {
        return orgRegistry.getTopHat(ORG_ID);
    }

    function _roleSubject(uint256 roleIndex) internal view returns (uint256) {
        return orgRegistry.getRoleHat(ORG_ID, roleIndex);
    }

    /// @dev Groups are registered after the roles in the same OrgRegistry list.
    function _groupSubject(uint256 groupIndex) internal view returns (uint256) {
        return orgRegistry.getRoleHat(ORG_ID, 2 + groupIndex);
    }

    function _assertPerm(IMembershipAuthority auth, uint256 subject, bytes32 key, bool expected) internal view {
        bool present = auth.getPerm(subject, key, bytes32(0)) & AccessV2PermKeys.EXISTS_BIT != 0;
        assertEq(present, expected, "perm row presence");
    }

    function testStaticBootstrapPinsAllAuthorityBearingModules() public {
        OrgDeployer.DeploymentParams memory params = _defaultParams(ORG_ID);
        params.autoUpgrade = false;
        vm.prank(orgOwner);
        OrgDeployer.DeploymentResult memory result = deployer.deployFullOrg(params);
        bytes32[3] memory types =
            [ModuleTypes.EXECUTOR_ID, ModuleTypes.HYBRID_VOTING_ID, ModuleTypes.MEMBERSHIP_AUTHORITY_ID];
        for (uint256 i; i < types.length; ++i) {
            SwitchableBeacon beacon =
                SwitchableBeacon(orgRegistry.getContractBeacon(keccak256(abi.encodePacked(ORG_ID, types[i]))));
            assertEq(uint256(beacon.mode()), uint256(SwitchableBeacon.Mode.Static));
            assertEq(beacon.owner(), result.executor);
            assertGt(beacon.implementation().code.length, 0);
        }
    }

    function _deployDefaultOrg(bytes32 orgId) internal returns (OrgDeployer.DeploymentResult memory) {
        vm.prank(orgOwner);
        return deployer.deployFullOrg(_defaultParams(orgId));
    }

    function _signDeployerRegistration(uint256 signerKey, OrgDeployer.DeploymentParams memory params)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("RegisterAccount(address user,string username,uint256 nonce,uint256 deadline)"),
                params.deployerAddress,
                keccak256(bytes(params.deployerUsername)),
                params.regNonce,
                params.regDeadline
            )
        );
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", UniversalAccountRegistry(accountRegProxy).DOMAIN_SEPARATOR(), structHash)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev The default fixture is the shape a legacy deploy produced, on v2 rails: an open Member
    ///      role (default-ALLOW, auto-joined by QuickJoin) and a titled Executive role, plus an
    ///      Executives group for restricted polls and manager delegation.
    function _defaultParams(bytes32 orgId) internal view returns (OrgDeployer.DeploymentParams memory params) {
        RoleConfigStructs.RoleConfig[] memory roles = new RoleConfigStructs.RoleConfig[](2);
        roles[0] = _role("DEFAULT", true, true, 0);
        roles[0].distribution.mintToDeployer = true;
        roles[0].distribution.additionalWearers = new address[](1);
        roles[0].distribution.additionalWearers[0] = address(0xB0A2D);
        roles[1] = _role("EXECUTIVE", true, false, 5);
        roles[1].distribution.mintToDeployer = true;

        RoleConfigStructs.GroupConfig[] memory groups = new RoleConfigStructs.GroupConfig[](1);
        uint256[] memory execMembers = new uint256[](1);
        execMembers[0] = ROLE_EXECUTIVE;
        groups[0] = RoleConfigStructs.GroupConfig({name: "Executives", memberRoleIndices: execMembers});

        params = OrgDeployer.DeploymentParams({
            orgId: orgId,
            orgName: "Hybrid DAO",
            metadataHash: bytes32(0),
            registryAddr: accountRegProxy,
            deployerAddress: orgOwner,
            deployerUsername: "",
            regDeadline: 0,
            regNonce: 0,
            regSignature: "",
            autoUpgrade: true,
            hybridThresholdPct: 50,
            ddThresholdPct: 50,
            hybridClasses: _buildLegacyClasses(60, 40, false, 4 ether),
            ddInitialTargets: new address[](0),
            roles: roles,
            groups: groups,
            roleAssignments: _buildDefaultRoleAssignments(),
            metadataAdminRoleIndex: ROLE_EXECUTIVE,
            passkeyEnabled: false,
            educationHubConfig: ModulesFactory.EducationHubConfig({enabled: true}),
            bootstrap: _emptyBootstrap(),
            paymasterConfig: _defaultPaymasterConfig(),
            taskManagerPerms: _emptyTaskManagerPerms(),
            hybridQuorum: 0,
            ddQuorum: 0,
            tokenName: "",
            tokenSymbol: ""
        });
    }

    function _role(string memory name, bool canVote, bool open, uint32 maxMembers)
        internal
        pure
        returns (RoleConfigStructs.RoleConfig memory)
    {
        return RoleConfigStructs.RoleConfig({
            name: name,
            image: "ipfs://role-image",
            metadataCID: bytes32(0),
            canVote: canVote,
            open: open,
            maxMembers: maxMembers,
            vouching: RoleConfigStructs.RoleVouchingConfig({enabled: false, quorum: 0, voucherRoleIndex: 0}),
            distribution: RoleConfigStructs.RoleDistributionConfig({
                mintToDeployer: false, additionalWearers: new address[](0)
            })
        });
    }

    /// @dev Bitmap encoding: bit 0 = role 0 (DEFAULT), bit 1 = role 1 (EXECUTIVE).
    function _buildDefaultRoleAssignments() internal pure returns (OrgDeployer.RoleAssignments memory) {
        return OrgDeployer.RoleAssignments({
            quickJoinRolesBitmap: 1,
            tokenMemberRolesBitmap: 1,
            tokenApproverRolesBitmap: 2,
            taskCreatorRolesBitmap: 2,
            educationCreatorRolesBitmap: 2,
            educationMemberRolesBitmap: 1,
            hybridProposalCreatorRolesBitmap: 2,
            ddVotingRolesBitmap: 1,
            ddCreatorRolesBitmap: 2
        });
    }

    function _emptyRoleAssignments() internal pure returns (OrgDeployer.RoleAssignments memory ra) {}

    function _defaultPaymasterConfig() internal pure returns (OrgDeployer.PaymasterConfig memory) {
        return OrgDeployer.PaymasterConfig({
            operatorRoleIndex: ROLE_EXECUTIVE,
            autoWhitelistContracts: true,
            maxFeePerGas: 0,
            maxPriorityFeePerGas: 0,
            maxCallGas: 0,
            maxVerificationGas: 0,
            maxPreVerificationGas: 0,
            defaultBudgetCapPerEpoch: 0,
            defaultBudgetEpochLen: 0
        });
    }

    function _emptyBootstrap() internal pure returns (OrgDeployer.BootstrapConfig memory) {
        return OrgDeployer.BootstrapConfig({
            projects: new ITaskManagerBootstrap.BootstrapProjectConfig[](0),
            tasks: new ITaskManagerBootstrap.BootstrapTaskConfig[](0)
        });
    }

    function _emptyTaskManagerPerms() internal pure returns (OrgDeployer.TaskManagerPermConfig memory) {
        return OrgDeployer.TaskManagerPermConfig({roleIndices: new uint256[](0), masks: new uint8[](0)});
    }

    function _globalTaskPerms(uint256 roleIndex, uint8 mask)
        internal
        pure
        returns (OrgDeployer.TaskManagerPermConfig memory cfg)
    {
        cfg.roleIndices = new uint256[](1);
        cfg.masks = new uint8[](1);
        cfg.roleIndices[0] = roleIndex;
        cfg.masks[0] = mask;
    }

    function _bootstrapWithProject() internal pure returns (OrgDeployer.BootstrapConfig memory) {
        ITaskManagerBootstrap.BootstrapProjectConfig[] memory projects =
            new ITaskManagerBootstrap.BootstrapProjectConfig[](1);

        uint256[] memory execOnly = new uint256[](1);
        execOnly[0] = ROLE_EXECUTIVE;
        uint256[] memory both = new uint256[](2);
        both[0] = ROLE_DEFAULT;
        both[1] = ROLE_EXECUTIVE;

        projects[0] = ITaskManagerBootstrap.BootstrapProjectConfig({
            title: bytes("Getting Started"),
            metadataHash: bytes32(0),
            cap: 1000 ether,
            managers: new address[](0),
            createHats: execOnly,
            claimHats: both,
            reviewHats: execOnly,
            assignHats: execOnly,
            bountyTokens: new address[](0),
            bountyCaps: new uint256[](0)
        });

        return
            OrgDeployer.BootstrapConfig({projects: projects, tasks: new ITaskManagerBootstrap.BootstrapTaskConfig[](0)});
    }

    /// @dev One project that names only the EXECUTIVE role, so role 0 produces an empty mask.
    function _bootstrapWithExecutiveOnlyProject() internal pure returns (OrgDeployer.BootstrapConfig memory) {
        ITaskManagerBootstrap.BootstrapProjectConfig[] memory projects =
            new ITaskManagerBootstrap.BootstrapProjectConfig[](1);

        uint256[] memory execOnly = new uint256[](1);
        execOnly[0] = ROLE_EXECUTIVE;

        projects[0] = ITaskManagerBootstrap.BootstrapProjectConfig({
            title: bytes("Execs Only"),
            metadataHash: bytes32(0),
            cap: 1000 ether,
            managers: new address[](0),
            createHats: execOnly,
            claimHats: new uint256[](0),
            reviewHats: execOnly,
            assignHats: new uint256[](0),
            bountyTokens: new address[](0),
            bountyCaps: new uint256[](0)
        });

        return
            OrgDeployer.BootstrapConfig({projects: projects, tasks: new ITaskManagerBootstrap.BootstrapTaskConfig[](0)});
    }

    function _buildLegacyClasses(uint8 ddSplit, uint8 ptSplit, bool quadratic, uint256 minBal)
        internal
        pure
        returns (IHybridVotingInit.ClassConfig[] memory classes)
    {
        uint256[] memory emptyHats = new uint256[](0);
        classes = new IHybridVotingInit.ClassConfig[](2);
        classes[0] = IHybridVotingInit.ClassConfig({
            strategy: IHybridVotingInit.ClassStrategy.DIRECT,
            slicePct: ddSplit,
            quadratic: false,
            minBalance: 0,
            asset: address(0),
            hatIds: emptyHats
        });
        classes[1] = IHybridVotingInit.ClassConfig({
            strategy: IHybridVotingInit.ClassStrategy.ERC20_BAL,
            slicePct: ptSplit,
            quadratic: quadratic,
            minBalance: minBal,
            asset: address(0), // backfilled with the soulbound participation token
            hatIds: emptyHats
        });
    }

    /// @dev Seeds the PaymasterHub global rulebook so Mirror-mode orgs resolve sponsored selectors.
    function _seedGlobalRulebook() internal {
        (bytes32[] memory typeIds, bytes4[] memory selectors, bool[] memory allowedFlags, uint32[] memory hints) =
            DefaultGlobalRules.defaults();
        vm.prank(address(poaManager));
        paymasterHub.setGlobalRulesBatch(typeIds, selectors, allowedFlags, hints);
    }

    /// @dev Registers a username then quick-joins, the ordinary self-service onboarding path.
    function _join(OrgDeployer.DeploymentResult memory r, address user, string memory username) internal {
        vm.prank(user);
        UniversalAccountRegistry(accountRegProxy).registerAccount(username);
        vm.prank(user);
        QuickJoin(r.quickJoin).quickJoinWithUser();
    }
}
