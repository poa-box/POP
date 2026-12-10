// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "forge-std/console.sol";
import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

// Shared contract type registry (single source of truth for the application types)
import {DeployHelper} from "../helpers/DeployHelper.s.sol";

// Infrastructure
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {AuthorityRouter} from "../../src/AuthorityRouter.sol";
import {DefaultGlobalRules} from "../helpers/DefaultGlobalRules.sol";
import {UniversalAccountRegistry} from "../../src/UniversalAccountRegistry.sol";

// Factories
import {GovernanceFactory} from "../../src/factories/GovernanceFactory.sol";
import {AccessFactory} from "../../src/factories/AccessFactory.sol";
import {ModulesFactory} from "../../src/factories/ModulesFactory.sol";

// Cross-chain
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {IMembershipAuthority} from "../../src/interfaces/IMembershipAuthority.sol";
import {Executor} from "../../src/Executor.sol";
import {ProtocolGenesis} from "../helpers/ProtocolGenesis.sol";
import {ProtocolCustody} from "../helpers/ProtocolCustody.sol";
import {ProtocolTimelock} from "../../src/ProtocolTimelock.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {IMailbox} from "../../src/crosschain/interfaces/IHyperlane.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";

// Config structs

// ════════════════════════════════════════════════════════════════
//  STEP 1: Deploy Home Chain
// ════════════════════════════════════════════════════════════════

/**
 * @title DeployHomeChain
 * @notice Deploys full protocol infrastructure, governance org, DeterministicDeployer,
 *         and PoaManagerHub on the home chain. Hub ownership stays with deployer
 *         until satellites are registered (see RegisterAndTransfer).
 *
 * Environment Variables:
 *   Required: PRIVATE_KEY, MAILBOX, HUB_DOMAIN
 *     HUB_DOMAIN - Hyperlane domain ID for the home chain
 *       Ethereum=1, Arbitrum=42161, Optimism=10, Gnosis=100
 *   Optional (IPFS metadata):
 *     ORG_METADATA_HASH         - bytes32 IPFS CID sha256 digest for org metadata
 *     MEMBER_ROLE_IMAGE         - IPFS URI for MEMBER role image (e.g. "ipfs://Qm...")
 *     MEMBER_ROLE_METADATA      - bytes32 IPFS CID for MEMBER role metadata
 *     CONTRIBUTOR_ROLE_IMAGE    - IPFS URI for CONTRIBUTOR role image
 *     CONTRIBUTOR_ROLE_METADATA - bytes32 IPFS CID for CONTRIBUTOR role metadata
 *
 * Usage:
 *   PRIVATE_KEY=0x... MAILBOX=0x... HUB_DOMAIN=1 \
 *   ORG_METADATA_HASH=0x... MEMBER_ROLE_IMAGE="ipfs://Qm..." \
 *   forge script script/MainDeploy.s.sol:DeployHomeChain \
 *     --rpc-url $HOME_RPC --broadcast --slow
 */
contract DeployHomeChain is DeployHelper {
    /*═══════════════════════════ CONSTANTS ═══════════════════════════*/

    bytes32 public constant DD_SALT = keccak256("POA_DETERMINISTIC_DEPLOYER_V1");

    /*═══════════════════════════ RESULT STRUCTS ═══════════════════════════*/

    struct InfraResult {
        address timelock;
        address poaManager;
        address implRegistry;
        address orgRegistry;
        address orgDeployer;
        address paymasterHub;
        address authorityRouter;
        address globalAccountRegistry;
        address universalPasskeyFactory;
        address governanceFactory;
        address accessFactory;
        address modulesFactory;
    }

    /*═══════════════════════════ MAIN ═══════════════════════════*/

    function run() public {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address mailboxAddr = vm.envAddress("MAILBOX");
        uint32 hubDomain = uint32(vm.envUint("HUB_DOMAIN"));
        address deployer = vm.addr(deployerKey);

        console.log("\n=== MainDeploy: Home Chain ===");
        console.log("Deployer:", deployer);
        console.log("Mailbox:", mailboxAddr);
        console.log("Hub domain:", hubDomain);

        vm.startBroadcast(deployerKey);

        // Verify hardcoded external contracts exist on this chain
        require(HATS_PROTOCOL.code.length > 0, "Hats Protocol not deployed on this chain");
        require(ENTRY_POINT_V07.code.length > 0, "EntryPoint v0.7 not deployed on this chain");

        // 1. Deploy DeterministicDeployer
        address dd = _deployDeterministicDeployer(deployer);

        // 2. Deploy full infrastructure
        InfraResult memory infra = _deployInfrastructure(deployer);

        // 3. Deploy PoaManagerHub and transfer PoaManager ownership to it
        PoaManagerHub hub = new PoaManagerHub(infra.poaManager, mailboxAddr);
        PoaManager(infra.poaManager).transferOwnership(address(hub));
        console.log("PoaManagerHub:", address(hub));
        console.log("PoaManager ownership transferred to Hub");

        // 4. Deploy governance org
        OrgDeployer.DeploymentResult memory orgResult = _deployGovernanceOrg(infra, deployer);

        address canceller = vm.envAddress("GOVERNANCE_CANCELLER");
        require(canceller != deployer, "Use an independent canceller");
        infra.timelock = address(new ProtocolTimelock(orgResult.executor, canceller, vm.envUint("GOVERNANCE_DELAY")));

        // 5. Fund Executor with ETH for Hyperlane fees
        (bool sent,) = payable(orgResult.executor).call{value: 0.005 ether}("");
        require(sent, "Failed to fund executor");
        console.log("Executor funded with 0.005 ETH for Hyperlane fees");

        // 6. Register deployer username on GlobalAccountRegistry
        string memory deployerUsername = vm.envOr("DEPLOYER_USERNAME", string("hudsonhrh"));
        if (bytes(deployerUsername).length > 0) {
            UniversalAccountRegistry globalReg = UniversalAccountRegistry(infra.globalAccountRegistry);
            if (bytes(globalReg.getUsername(deployer)).length == 0) {
                globalReg.registerAccount(deployerUsername);
                console.log("Deployer registered as:", deployerUsername);
            }
        }

        vm.stopBroadcast();

        // 7. Write state JSON
        _writeState(dd, infra, address(hub), orgResult, hubDomain);

        console.log("\n=== Home Chain Deployment Complete ===");
        console.log("Hub ownership remains with deployer for satellite registration.");
        console.log("Next: Deploy satellites, then run RegisterAndTransfer.");
    }

    /*═══════════════════════════ DETERMINISTIC DEPLOYER ═══════════════════════════*/

    function _deployDeterministicDeployer(address owner) internal returns (address) {
        bytes memory creationCode = abi.encodePacked(type(DeterministicDeployer).creationCode, abi.encode(owner));
        address predicted =
            vm.computeCreate2Address(DD_SALT, keccak256(creationCode), 0x4e59b44847b379578588920cA78FbF26c0B4956C);

        if (predicted.code.length > 0) {
            console.log("DeterministicDeployer already deployed:", predicted);
            return predicted;
        }

        DeterministicDeployer dd = new DeterministicDeployer{salt: DD_SALT}(owner);
        console.log("DeterministicDeployer:", address(dd));
        require(address(dd) == predicted, "DD address mismatch");
        return address(dd);
    }

    /*═══════════════════════════ INFRASTRUCTURE ═══════════════════════════*/

    function _deployInfrastructure(address deployer) internal returns (InfraResult memory infra) {
        // Deploy infrastructure implementations (app types deployed via _deployAndRegisterTypes below)
        address implRegImpl = address(new ImplementationRegistry());
        address orgRegImpl = address(new OrgRegistry());
        address deployerImpl = address(new OrgDeployer());

        // Deploy PoaManager
        infra.poaManager = address(new PoaManager(address(0)));
        console.log("PoaManager:", infra.poaManager);

        // Setup ImplementationRegistry
        PoaManager(infra.poaManager).addContractType("ImplementationRegistry", implRegImpl);
        address implRegBeacon = PoaManager(infra.poaManager).getBeaconById(keccak256("ImplementationRegistry"));
        bytes memory implRegInit = abi.encodeWithSignature("initialize(address)", deployer);
        infra.implRegistry = address(new BeaconProxy(implRegBeacon, implRegInit));
        PoaManager(infra.poaManager).updateImplRegistry(infra.implRegistry);
        ImplementationRegistry(infra.implRegistry)
            .registerImplementation("ImplementationRegistry", "v1", implRegImpl, true);
        ImplementationRegistry(infra.implRegistry).transferOwnership(infra.poaManager);
        console.log("ImplementationRegistry:", infra.implRegistry);

        // Register OrgRegistry and OrgDeployer
        PoaManager(infra.poaManager).addContractType("OrgRegistry", orgRegImpl);
        PoaManager(infra.poaManager).addContractType("OrgDeployer", deployerImpl);

        // Deploy OrgRegistry proxy
        address orgRegBeacon = PoaManager(infra.poaManager).getBeaconById(keccak256("OrgRegistry"));
        bytes memory orgRegInit = abi.encodeWithSignature("initialize(address,address)", deployer, HATS_PROTOCOL);
        infra.orgRegistry = address(new BeaconProxy(orgRegBeacon, orgRegInit));
        console.log("OrgRegistry:", infra.orgRegistry);

        // Deploy factories
        infra.governanceFactory = address(new GovernanceFactory());
        infra.accessFactory = address(new AccessFactory());
        infra.modulesFactory = address(new ModulesFactory());

        // Deploy PaymasterHub
        address paymasterHubImpl = address(new PaymasterHub());
        PoaManager(infra.poaManager).addContractType("PaymasterHub", paymasterHubImpl);
        address paymasterHubBeacon = PoaManager(infra.poaManager).getBeaconById(keccak256("PaymasterHub"));
        bytes memory paymasterHubInit = abi.encodeWithSignature(
            "initialize(address,address,address)", ENTRY_POINT_V07, HATS_PROTOCOL, infra.poaManager
        );
        infra.paymasterHub = address(new BeaconProxy(paymasterHubBeacon, paymasterHubInit));
        uint256 solidarityFund = vm.envOr("SOLIDARITY_FUND", INITIAL_SOLIDARITY_FUND);
        PaymasterHub(payable(infra.paymasterHub)).donateToSolidarity{value: solidarityFund}();
        console.log("PaymasterHub:", infra.paymasterHub);

        // Unpause solidarity distribution so onboarding can use the fund
        // (initialize() sets distributionPaused=true for collection-only mode)
        PoaManager(infra.poaManager)
            .adminCall(infra.paymasterHub, abi.encodeWithSignature("unpauseSolidarityDistribution()"));
        console.log("Solidarity distribution unpaused for onboarding");

        // Access-v2 read path: deploy the AuthorityRouter singleton and repoint the hub + OrgRegistry
        // at it (see DeployHelper._wireAuthorityRouter — without this every org-admin surface is dead).
        {
            address routerImpl = address(new AuthorityRouter());
            PoaManager(infra.poaManager).addContractType("AuthorityRouter", routerImpl);
            infra.authorityRouter = _wireAuthorityRouter(
                PoaManager(infra.poaManager), routerImpl, infra.orgRegistry, infra.paymasterHub, deployer
            );
        }

        // Seed the global rulebook — without this, orgs deployed with autoWhitelistContracts
        // resolve ZERO sponsored selectors (the deployer registers target types only).
        {
            (
                bytes32[] memory grTypeIds,
                bytes4[] memory grSelectors,
                bool[] memory grAllowed,
                uint32[] memory grHints
            ) = DefaultGlobalRules.defaults();
            PoaManager(infra.poaManager)
                .adminCall(
                    infra.paymasterHub,
                    abi.encodeWithSignature(
                        "setGlobalRulesBatch(bytes32[],bytes4[],bool[],uint32[])",
                        grTypeIds,
                        grSelectors,
                        grAllowed,
                        grHints
                    )
                );
            console.log("Global rulebook seeded with entries:", grTypeIds.length);
        }

        // Deploy OrgDeployer proxy
        address deployerBeacon = PoaManager(infra.poaManager).getBeaconById(keccak256("OrgDeployer"));
        bytes memory orgDeployerInit = abi.encodeWithSignature(
            "initialize(address,address,address,address,address,address,address)",
            infra.governanceFactory,
            infra.accessFactory,
            infra.modulesFactory,
            infra.poaManager,
            infra.orgRegistry,
            HATS_PROTOCOL,
            infra.paymasterHub
        );
        infra.orgDeployer = address(new BeaconProxy(deployerBeacon, orgDeployerInit));
        console.log("OrgDeployer:", infra.orgDeployer);

        // Transfer OrgRegistry ownership
        OrgRegistry(infra.orgRegistry).transferOwnership(infra.orgDeployer);

        // Authorize OrgDeployer to register orgs with PaymasterHub
        PoaManager(infra.poaManager)
            .adminCall(infra.paymasterHub, abi.encodeWithSignature("setOrgRegistrar(address)", infra.orgDeployer));
        console.log("OrgDeployer authorized as orgRegistrar on PaymasterHub");

        // Deploy and register all application contract types (single source of truth in DeployHelper)
        PoaManager pm = PoaManager(infra.poaManager);
        _deployAndRegisterTypes(pm);

        // Deploy global account registry
        address accRegBeacon = pm.getBeaconById(keccak256("UniversalAccountRegistry"));
        bytes memory accRegInit = abi.encodeWithSignature("initialize(address)", deployer);
        infra.globalAccountRegistry = address(new BeaconProxy(accRegBeacon, accRegInit));
        console.log("GlobalAccountRegistry:", infra.globalAccountRegistry);

        // Configure onboarding with registry address (must come after registry deployment)
        PoaManager(infra.poaManager)
            .adminCall(
                infra.paymasterHub,
                abi.encodeWithSignature(
                    "setOnboardingConfig(uint128,uint128,uint8,bool,address)",
                    uint128(0.01 ether),
                    uint128(1000),
                    uint8(3),
                    true,
                    infra.globalAccountRegistry
                )
            );
        console.log("Onboarding config set: registry:", infra.globalAccountRegistry);

        // Configure org deployment sponsorship (must come after OrgDeployer deployment)
        PoaManager(infra.poaManager)
            .adminCall(
                infra.paymasterHub,
                abi.encodeWithSignature(
                    "setOrgDeployConfig(uint128,uint128,uint8,bool,address)",
                    uint128(0.05 ether),
                    uint128(100),
                    uint8(2),
                    true,
                    infra.orgDeployer
                )
            );
        console.log("Org deploy config set: orgDeployer:", infra.orgDeployer);

        // Deploy universal PasskeyAccountFactory
        address passkeyAccountBeacon = pm.getBeaconById(keccak256("PasskeyAccount"));
        address passkeyFactoryBeaconAddr = pm.getBeaconById(keccak256("PasskeyAccountFactory"));
        bytes memory passkeyFactoryInit = abi.encodeWithSignature(
            "initialize(address,address,address,uint48)",
            infra.poaManager,
            passkeyAccountBeacon,
            POA_GUARDIAN,
            uint48(7 days)
        );
        infra.universalPasskeyFactory = address(new BeaconProxy(passkeyFactoryBeaconAddr, passkeyFactoryInit));
        PoaManager(infra.poaManager)
            .adminCall(
                infra.orgDeployer,
                abi.encodeWithSignature("setUniversalPasskeyFactory(address)", infra.universalPasskeyFactory)
            );
        // Wire up universal factory to GlobalAccountRegistry (owner = deployer)
        UniversalAccountRegistry(infra.globalAccountRegistry).setPasskeyFactory(infra.universalPasskeyFactory);
        // Transfer ownership to PoaManager so governance can manage via adminCall
        UniversalAccountRegistry(infra.globalAccountRegistry).transferOwnership(infra.poaManager);
        console.log("UniversalPasskeyFactory:", infra.universalPasskeyFactory);
        console.log("GlobalAccountRegistry ownership -> PoaManager");

        // Register infrastructure for subgraph indexing
        pm.registerInfrastructure(
            infra.orgDeployer,
            infra.orgRegistry,
            infra.implRegistry,
            infra.paymasterHub,
            infra.globalAccountRegistry,
            infra.universalPasskeyFactory
        );

        console.log("--- Infrastructure Complete ---");
    }

    /*═══════════════════════════ GOVERNANCE ORG ═══════════════════════════*/

    function _deployGovernanceOrg(InfraResult memory infra, address deployer)
        internal
        returns (OrgDeployer.DeploymentResult memory)
    {
        OrgDeployer.DeploymentParams memory params = ProtocolGenesis.paramsFor(infra.globalAccountRegistry, deployer);
        console.log("\nDeploying governance org: Poa");

        OrgDeployer.DeploymentResult memory result = OrgDeployer(infra.orgDeployer).deployFullOrg(params);

        console.log("Executor:", result.executor);
        console.log("HybridVoting:", result.hybridVoting);
        console.log("DirectDemocracyVoting:", result.directDemocracyVoting);
        console.log("QuickJoin:", result.quickJoin);
        console.log("ParticipationToken:", result.participationToken);
        console.log("TaskManager:", result.taskManager);
        console.log("EducationHub:", result.educationHub);
        console.log("PaymentManager:", result.paymentManager);

        return result;
    }

    /*═══════════════════════════ STATE OUTPUT ═══════════════════════════*/

    function _writeState(
        address dd,
        InfraResult memory infra,
        address hub,
        OrgDeployer.DeploymentResult memory org,
        uint32 hubDomain
    ) internal {
        // Build governance object
        string memory gov = "governance";
        vm.serializeAddress(gov, "executor", org.executor);
        vm.serializeAddress(gov, "hybridVoting", org.hybridVoting);
        vm.serializeAddress(gov, "directDemocracyVoting", org.directDemocracyVoting);
        vm.serializeAddress(gov, "quickJoin", org.quickJoin);
        vm.serializeAddress(gov, "participationToken", org.participationToken);
        vm.serializeAddress(gov, "taskManager", org.taskManager);
        vm.serializeAddress(gov, "educationHub", org.educationHub);
        string memory govJson = vm.serializeAddress(gov, "paymentManager", org.paymentManager);

        // Build homeChain object
        string memory home = "homeChain";
        vm.serializeUint(home, "hubDomain", uint256(hubDomain));
        vm.serializeAddress(home, "poaManager", infra.poaManager);
        vm.serializeAddress(home, "implRegistry", infra.implRegistry);
        vm.serializeAddress(home, "orgRegistry", infra.orgRegistry);
        vm.serializeAddress(home, "orgDeployer", infra.orgDeployer);
        vm.serializeAddress(home, "paymasterHub", infra.paymasterHub);
        vm.serializeAddress(home, "authorityRouter", infra.authorityRouter);
        vm.serializeAddress(home, "globalAccountRegistry", infra.globalAccountRegistry);
        vm.serializeAddress(home, "universalPasskeyFactory", infra.universalPasskeyFactory);
        vm.serializeAddress(home, "governanceFactory", infra.governanceFactory);
        vm.serializeAddress(home, "accessFactory", infra.accessFactory);
        vm.serializeAddress(home, "modulesFactory", infra.modulesFactory);
        vm.serializeAddress(home, "hub", hub);
        vm.serializeAddress(home, "timelock", infra.timelock);
        string memory homeJson = vm.serializeString(home, "governance", govJson);

        // Build root object
        string memory root = "root";
        vm.serializeAddress(root, "deterministicDeployer", dd);
        string memory rootJson = vm.serializeString(root, "homeChain", homeJson);

        // Write main JSON, then add empty satellites array
        vm.writeJson(rootJson, "script/config/main-deploy-state.json");
        vm.writeJson("[]", "script/config/main-deploy-state.json", ".satellites");
        console.log("\nState written to script/main-deploy-state.json");
    }
}

// ════════════════════════════════════════════════════════════════
//  STEP 2: Deploy Satellite
// ════════════════════════════════════════════════════════════════

/**
 * @title DeploySatellite
 * @notice Deploys satellite infrastructure on a remote chain with deterministic
 *         implementation addresses and a PoaManagerSatellite.
 *
 * Environment Variables:
 *   Required: PRIVATE_KEY, MAILBOX, SATELLITE_DOMAIN
 *     SATELLITE_DOMAIN - Hyperlane domain ID for the satellite chain
 *       Ethereum=1, Arbitrum=42161, Optimism=10, Gnosis=100
 *
 * Usage:
 *   PRIVATE_KEY=0x... MAILBOX=0x... SATELLITE_DOMAIN=42161 \
 *   forge script script/MainDeploy.s.sol:DeploySatellite \
 *     --rpc-url $SATELLITE_RPC --broadcast --slow
 */
contract DeploySatellite is DeployHelper {
    bytes32 public constant DD_SALT = keccak256("POA_DETERMINISTIC_DEPLOYER_V1");

    struct SatelliteInfraResult {
        address orgRegistry;
        address orgDeployer;
        address paymasterHub;
        address authorityRouter;
        address globalAccountRegistry;
        address universalPasskeyFactory;
        address governanceFactory;
        address accessFactory;
        address modulesFactory;
    }

    function run() public {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address mailboxAddr = vm.envAddress("MAILBOX");
        address deployer = vm.addr(deployerKey);

        // Read hub address and domain from state file
        string memory state = vm.readFile("script/config/main-deploy-state.json");
        address hubAddress = vm.parseJsonAddress(state, ".homeChain.hub");
        uint32 hubDomain = uint32(vm.parseJsonUint(state, ".homeChain.hubDomain"));

        console.log("\n=== MainDeploy: Satellite Chain ===");
        console.log("Deployer:", deployer);
        console.log("Hub domain:", hubDomain);
        console.log("Hub address:", hubAddress);
        console.log("Mailbox:", mailboxAddr);

        vm.startBroadcast(deployerKey);

        // Verify external contracts exist on this chain
        require(HATS_PROTOCOL.code.length > 0, "Hats Protocol not deployed on this chain");
        require(ENTRY_POINT_V07.code.length > 0, "EntryPoint v0.7 not deployed on this chain");

        // 1. Deploy DeterministicDeployer if needed
        address ddAddr = _deployDeterministicDeployer(deployer);
        DeterministicDeployer dd = DeterministicDeployer(ddAddr);

        // 2. Deploy local PoaManager + ImplementationRegistry
        PoaManager pm = new PoaManager(address(0));

        ImplementationRegistry regImpl = new ImplementationRegistry();
        pm.addContractType("ImplementationRegistry", address(regImpl));
        address regBeacon = pm.getBeaconById(keccak256("ImplementationRegistry"));
        bytes memory regInit = abi.encodeWithSignature("initialize(address)", deployer);
        ImplementationRegistry reg = ImplementationRegistry(address(new BeaconProxy(regBeacon, regInit)));
        pm.updateImplRegistry(address(reg));
        reg.registerImplementation("ImplementationRegistry", "v1", address(regImpl), true);
        reg.transferOwnership(address(pm));
        console.log("ImplementationRegistry:", address(reg));

        // 3. Deploy infrastructure types via DD and register on PoaManager
        _deployAndRegisterInfraTypesDD(pm, dd);

        // 4. Deploy application types via DD and register
        _deployAndRegisterTypesDD(pm, dd);

        // 5. Deploy full infrastructure
        SatelliteInfraResult memory infra = _deploySatelliteInfrastructure(pm, deployer);

        // 6. Register infrastructure for subgraph indexing
        pm.registerInfrastructure(
            infra.orgDeployer,
            infra.orgRegistry,
            address(reg),
            infra.paymasterHub,
            infra.globalAccountRegistry,
            infra.universalPasskeyFactory
        );
        console.log("Infrastructure registered for subgraph indexing");

        // 7. Deploy PoaManagerSatellite (AFTER all wiring)
        PoaManagerSatellite satellite = new PoaManagerSatellite(address(pm), mailboxAddr, hubDomain, hubAddress);
        console.log("PoaManagerSatellite:", address(satellite));

        // 8. Transfer PoaManager ownership to Satellite (MUST BE LAST)
        pm.transferOwnership(address(satellite));
        console.log("PoaManager ownership transferred to Satellite");
        address controller = vm.envAddress("SATELLITE_TIMELOCK");
        ProtocolCustody.verify(
            controller,
            vm.envAddress("SATELLITE_PROPOSER"),
            vm.envAddress("SATELLITE_CANCELLER"),
            vm.envUint("SATELLITE_DELAY"),
            vm.envBytes32("SATELLITE_TIMELOCK_RUNTIME_HASH")
        );
        satellite.transferOwnership(controller);
        console.log("Local timelock must accept satellite ownership:", controller);

        vm.stopBroadcast();

        // Write state
        _writeSatelliteState(pm, reg, satellite, infra);

        console.log("\n=== Satellite Deployment Complete ===");
    }

    function _deploySatelliteInfrastructure(PoaManager pm, address deployer)
        internal
        returns (SatelliteInfraResult memory infra)
    {
        // --- Deploy stateless factories ---
        infra.governanceFactory = address(new GovernanceFactory());
        infra.accessFactory = address(new AccessFactory());
        infra.modulesFactory = address(new ModulesFactory());
        console.log("Factories deployed");

        // --- OrgRegistry proxy ---
        address orgRegBeacon = pm.getBeaconById(keccak256("OrgRegistry"));
        bytes memory orgRegInit = abi.encodeWithSignature("initialize(address,address)", deployer, HATS_PROTOCOL);
        infra.orgRegistry = address(new BeaconProxy(orgRegBeacon, orgRegInit));
        console.log("OrgRegistry:", infra.orgRegistry);

        // --- PaymasterHub proxy ---
        address paymasterHubBeacon = pm.getBeaconById(keccak256("PaymasterHub"));
        bytes memory paymasterHubInit =
            abi.encodeWithSignature("initialize(address,address,address)", ENTRY_POINT_V07, HATS_PROTOCOL, address(pm));
        infra.paymasterHub = address(new BeaconProxy(paymasterHubBeacon, paymasterHubInit));
        uint256 solidarityFund = vm.envOr("SOLIDARITY_FUND", INITIAL_SOLIDARITY_FUND);
        PaymasterHub(payable(infra.paymasterHub)).donateToSolidarity{value: solidarityFund}();
        console.log("PaymasterHub:", infra.paymasterHub);

        // Unpause solidarity distribution so onboarding can use the fund
        // (initialize() sets distributionPaused=true for collection-only mode)
        pm.adminCall(infra.paymasterHub, abi.encodeWithSignature("unpauseSolidarityDistribution()"));
        console.log("Solidarity distribution unpaused for onboarding");

        // --- AuthorityRouter singleton (Access-v2 read path) ---
        // The impl was DD-deployed + type-registered by _deployAndRegisterInfraTypesDD; the singleton
        // proxy is wired here, before OrgRegistry ownership leaves the deployer.
        infra.authorityRouter = _wireAuthorityRouter(
            pm,
            pm.getCurrentImplementationById(keccak256("AuthorityRouter")),
            infra.orgRegistry,
            infra.paymasterHub,
            deployer
        );

        // --- OrgDeployer proxy ---
        address deployerBeacon = pm.getBeaconById(keccak256("OrgDeployer"));
        bytes memory orgDeployerInit = abi.encodeWithSignature(
            "initialize(address,address,address,address,address,address,address)",
            infra.governanceFactory,
            infra.accessFactory,
            infra.modulesFactory,
            address(pm),
            infra.orgRegistry,
            HATS_PROTOCOL,
            infra.paymasterHub
        );
        infra.orgDeployer = address(new BeaconProxy(deployerBeacon, orgDeployerInit));
        console.log("OrgDeployer:", infra.orgDeployer);

        // --- Wire OrgRegistry ownership to OrgDeployer ---
        OrgRegistry(infra.orgRegistry).transferOwnership(infra.orgDeployer);

        // --- Authorize OrgDeployer as org registrar on PaymasterHub ---
        pm.adminCall(infra.paymasterHub, abi.encodeWithSignature("setOrgRegistrar(address)", infra.orgDeployer));
        console.log("OrgDeployer authorized as orgRegistrar on PaymasterHub");

        // --- Deploy GlobalAccountRegistry ---
        address accRegBeacon = pm.getBeaconById(keccak256("UniversalAccountRegistry"));
        bytes memory accRegInit = abi.encodeWithSignature("initialize(address)", deployer);
        infra.globalAccountRegistry = address(new BeaconProxy(accRegBeacon, accRegInit));
        console.log("GlobalAccountRegistry:", infra.globalAccountRegistry);

        // Configure onboarding with registry address (must come after registry deployment)
        pm.adminCall(
            infra.paymasterHub,
            abi.encodeWithSignature(
                "setOnboardingConfig(uint128,uint128,uint8,bool,address)",
                uint128(0.01 ether),
                uint128(1000),
                uint8(3),
                true,
                infra.globalAccountRegistry
            )
        );
        console.log("Onboarding config set: registry:", infra.globalAccountRegistry);

        // Configure org deployment sponsorship (must come after OrgDeployer deployment)
        pm.adminCall(
            infra.paymasterHub,
            abi.encodeWithSignature(
                "setOrgDeployConfig(uint128,uint128,uint8,bool,address)",
                uint128(0.05 ether),
                uint128(100),
                uint8(2),
                true,
                infra.orgDeployer
            )
        );
        console.log("Org deploy config set: orgDeployer:", infra.orgDeployer);

        // --- Deploy UniversalPasskeyFactory ---
        address passkeyAccountBeacon = pm.getBeaconById(keccak256("PasskeyAccount"));
        address passkeyFactoryBeacon = pm.getBeaconById(keccak256("PasskeyAccountFactory"));
        bytes memory passkeyFactoryInit = abi.encodeWithSignature(
            "initialize(address,address,address,uint48)",
            address(pm),
            passkeyAccountBeacon,
            POA_GUARDIAN,
            uint48(7 days)
        );
        infra.universalPasskeyFactory = address(new BeaconProxy(passkeyFactoryBeacon, passkeyFactoryInit));
        console.log("UniversalPasskeyFactory:", infra.universalPasskeyFactory);

        // --- Wire passkey factory to OrgDeployer ---
        pm.adminCall(
            infra.orgDeployer,
            abi.encodeWithSignature("setUniversalPasskeyFactory(address)", infra.universalPasskeyFactory)
        );

        // --- Wire passkey factory to GlobalAccountRegistry ---
        UniversalAccountRegistry(infra.globalAccountRegistry).setPasskeyFactory(infra.universalPasskeyFactory);
        // Transfer ownership to PoaManager so home chain governance can manage via adminCall
        UniversalAccountRegistry(infra.globalAccountRegistry).transferOwnership(address(pm));
        console.log("GlobalAccountRegistry ownership -> PoaManager");

        console.log("--- Satellite Infrastructure Complete ---");
    }

    function _writeSatelliteState(
        PoaManager pm,
        ImplementationRegistry reg,
        PoaManagerSatellite satellite,
        SatelliteInfraResult memory infra
    ) internal {
        uint32 satDomain = uint32(vm.envUint("SATELLITE_DOMAIN"));

        string memory satObj = "satellite_state";
        vm.serializeUint(satObj, "domain", uint256(satDomain));
        vm.serializeUint(satObj, "chainId", block.chainid);
        vm.serializeAddress(satObj, "timelock", vm.envAddress("SATELLITE_TIMELOCK"));
        vm.serializeAddress(satObj, "satellite", address(satellite));
        vm.serializeAddress(satObj, "poaManager", address(pm));
        vm.serializeAddress(satObj, "implRegistry", address(reg));
        vm.serializeAddress(satObj, "orgRegistry", infra.orgRegistry);
        vm.serializeAddress(satObj, "orgDeployer", infra.orgDeployer);
        vm.serializeAddress(satObj, "paymasterHub", infra.paymasterHub);
        vm.serializeAddress(satObj, "authorityRouter", infra.authorityRouter);
        vm.serializeAddress(satObj, "globalAccountRegistry", infra.globalAccountRegistry);
        vm.serializeAddress(satObj, "universalPasskeyFactory", infra.universalPasskeyFactory);
        vm.serializeAddress(satObj, "governanceFactory", infra.governanceFactory);
        vm.serializeAddress(satObj, "accessFactory", infra.accessFactory);
        string memory satJson = vm.serializeAddress(satObj, "modulesFactory", infra.modulesFactory);

        string memory filename =
            string.concat("script/config/satellite-state-", vm.toString(uint256(satDomain)), ".json");
        vm.writeJson(satJson, filename);
        console.log("Satellite state written to", filename);
    }

    function _deployDeterministicDeployer(address owner) internal returns (address) {
        bytes memory creationCode = abi.encodePacked(type(DeterministicDeployer).creationCode, abi.encode(owner));
        address predicted =
            vm.computeCreate2Address(DD_SALT, keccak256(creationCode), 0x4e59b44847b379578588920cA78FbF26c0B4956C);

        if (predicted.code.length > 0) {
            console.log("DeterministicDeployer already deployed:", predicted);
            return predicted;
        }

        DeterministicDeployer dd = new DeterministicDeployer{salt: DD_SALT}(owner);
        console.log("DeterministicDeployer:", address(dd));
        require(address(dd) == predicted, "DD address mismatch");
        return address(dd);
    }
}

// ════════════════════════════════════════════════════════════════
//  STEP 3: Register Satellites & Transfer Hub Ownership
// ════════════════════════════════════════════════════════════════

/**
 * @title RegisterAndTransfer
 * @notice Registers satellites on the Hub and transfers Hub ownership to the
 *         governance org's Executor. Run on the home chain after all satellites
 *         are deployed.
 *
 *         Reads satellite info from the JSON state files written by DeploySatellite
 *         (satellite-state-{domain}.json). Provide satellite domains via numbered
 *         env vars.
 *
 * Usage:
 *   PRIVATE_KEY=0x... \
 *   NUM_SATELLITES=2 \
 *   SATELLITE_DOMAIN_0=84532 \
 *   SATELLITE_DOMAIN_1=421614 \
 *   forge script script/MainDeploy.s.sol:RegisterAndTransfer \
 *     --rpc-url $HOME_RPC --broadcast
 */
abstract contract ProtocolDeploymentChecks is Script {
    function _verifyPinnedGovernance(string memory state, address executor) internal {
        OrgRegistry registry = OrgRegistry(vm.parseJsonAddress(state, ".homeChain.orgRegistry"));
        string[8] memory modules = [
            "Executor",
            "HybridVoting",
            "DirectDemocracyVoting",
            "MembershipAuthority",
            "QuickJoin",
            "ParticipationToken",
            "TaskManager",
            "EducationHub"
        ];
        for (uint256 i; i < modules.length; ++i) {
            bytes32 id = keccak256(abi.encodePacked(keccak256("poa"), keccak256(bytes(modules[i]))));
            SwitchableBeacon beacon = SwitchableBeacon(registry.getContractBeacon(id));
            address proxy = registry.getOrgContract(keccak256("poa"), keccak256(bytes(modules[i])));
            ProtocolGenesis.verifyProxy(proxy, address(beacon));
            require(
                beacon.owner() == executor && beacon.pendingOwner() == address(0)
                    && beacon.mode() == SwitchableBeacon.Mode.Static,
                "Unpinned governance dependency"
            );
            require(
                beacon.implementation().codehash == vm.envBytes32(string.concat("EXPECTED_HASH_", modules[i])),
                "Unreviewed implementation"
            );
        }
    }

    function _verifyElectorate(string memory state, address executor) internal {
        bytes32 org = keccak256("poa");
        OrgRegistry registry = OrgRegistry(vm.parseJsonAddress(state, ".homeChain.orgRegistry"));
        HybridVoting governor = HybridVoting(registry.getOrgContract(org, keccak256("HybridVoting")));
        require(
            Executor(payable(executor)).allowedCaller() == address(governor)
                && Executor(payable(executor)).owner() == address(0),
            "Wrong executor custody"
        );
        IMembershipAuthority authority = IMembershipAuthority(governor.membershipAuthority());
        require(
            address(authority) == registry.getOrgContract(org, keccak256("MembershipAuthority"))
                && authority.executor() == executor,
            "Wrong membership authority"
        );
        address[] memory voters = vm.envAddress("GENESIS_VOTERS", ",");
        uint256 quorum = governor.quorum();
        require(
            voters.length > 0 && quorum <= voters.length && quorum == vm.envUint("GOVERNANCE_QUORUM")
                && governor.thresholdPct() == vm.envUint("GOVERNANCE_THRESHOLD_PCT"),
            "Voting policy mismatch"
        );
        ProtocolGenesis.verifySeats(registry, org, governor, authority, voters);
        ProtocolGenesis.verifyHistory(
            registry, org, address(authority), executor, vm.envUint("GOVERNANCE_ORG_DEPLOYMENT_BLOCK")
        );
        address[] memory libraries = vm.envAddress("GOVERNANCE_LINKED_LIBRARIES", ",");
        bytes32[] memory hashes = vm.envBytes32("GOVERNANCE_LIBRARY_HASHES", ",");
        require(libraries.length > 0 && libraries.length == hashes.length, "Missing library manifest");
        for (uint256 i; i < libraries.length; ++i) {
            require(libraries[i].code.length > 0 && libraries[i].codehash == hashes[i], "Unreviewed library");
        }
    }
}

contract RegisterAndTransfer is ProtocolDeploymentChecks {
    function run() public {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        uint256 numSatellites = vm.envUint("NUM_SATELLITES");

        // Read state
        string memory state = vm.readFile("script/config/main-deploy-state.json");
        address hubAddr = vm.parseJsonAddress(state, ".homeChain.hub");
        address executorAddr = vm.parseJsonAddress(state, ".homeChain.governance.executor");

        console.log("\n=== MainDeploy: Register Satellites & Transfer Ownership ===");
        console.log("Hub:", hubAddr);
        console.log("Executor:", executorAddr);
        console.log("Satellites to register:", numSatellites);

        _verifyPinnedGovernance(state, executorAddr);
        _verifyElectorate(state, executorAddr);
        vm.startBroadcast(deployerKey);

        PoaManagerHub hub = PoaManagerHub(payable(hubAddr));

        // Build set of already-registered active domains (for idempotent re-runs)
        uint256 existingCount = hub.satelliteCount();

        // Register each satellite by reading its state file
        for (uint256 i = 0; i < numSatellites; i++) {
            // Read domain from numbered env var (SATELLITE_DOMAIN_0, SATELLITE_DOMAIN_1, ...)
            string memory envKey = string.concat("SATELLITE_DOMAIN_", vm.toString(i));
            uint32 domain = uint32(vm.envUint(envKey));

            // Skip if this domain is already actively registered
            bool alreadyRegistered = false;
            for (uint256 j = 0; j < existingCount; j++) {
                (uint32 existingDomain,, bool active) = hub.satellites(j);
                if (existingDomain == domain && active) {
                    alreadyRegistered = true;
                    break;
                }
            }
            if (alreadyRegistered) {
                console.log("Satellite already registered, skipping domain:", domain);
                continue;
            }

            // Read satellite address from its state file
            string memory filename =
                string.concat("script/config/satellite-state-", vm.toString(uint256(domain)), ".json");
            string memory satState = vm.readFile(filename);
            address satAddr = vm.parseJsonAddress(satState, ".satellite");

            hub.registerSatellite(domain, satAddr);
            console.log("Registered satellite domain:", domain, "at", satAddr);
        }

        address timelock = vm.parseJsonAddress(state, ".homeChain.timelock");
        ProtocolCustody.verify(
            timelock,
            executorAddr,
            vm.envAddress("GOVERNANCE_CANCELLER"),
            vm.envUint("GOVERNANCE_DELAY"),
            vm.envBytes32("GOVERNANCE_TIMELOCK_RUNTIME_HASH")
        );
        if (hub.owner() != timelock && hub.pendingOwner() != timelock) hub.transferOwnership(timelock);
        console.log("Hub nominated target-side controller:", timelock);

        vm.stopBroadcast();

        console.log(
            "Governance must schedule hub.acceptOwnership through the timelock, then execute it after the delay."
        );
        console.log("VerifyDeployment is the final custody gate.");
    }
}

// ════════════════════════════════════════════════════════════════
//  STEP 4: Verify Deployment
// ════════════════════════════════════════════════════════════════

/**
 * @title VerifyDeployment
 * @notice Read-only verification of the full deployment. Checks ownership chain
 *         and satellite registration on home chain.
 *
 * Usage:
 *   forge script script/MainDeploy.s.sol:VerifyDeployment \
 *     --rpc-url $HOME_RPC
 */
contract VerifyDeployment is ProtocolDeploymentChecks {
    function run() public {
        string memory state = vm.readFile("script/config/main-deploy-state.json");
        address hubAddr = vm.parseJsonAddress(state, ".homeChain.hub");
        address executorAddr = vm.parseJsonAddress(state, ".homeChain.governance.executor");
        address pmAddr = vm.parseJsonAddress(state, ".homeChain.poaManager");
        address orgDeployerAddr = vm.parseJsonAddress(state, ".homeChain.orgDeployer");

        console.log("\n=== Deployment Verification (Home Chain) ===");

        uint256 checks;
        uint256 passed;

        // Check Hub owner
        address timelock = vm.parseJsonAddress(state, ".homeChain.timelock");
        ProtocolCustody.verify(
            timelock,
            executorAddr,
            vm.envAddress("GOVERNANCE_CANCELLER"),
            vm.envUint("GOVERNANCE_DELAY"),
            vm.envBytes32("GOVERNANCE_TIMELOCK_RUNTIME_HASH")
        );
        address expectedMailbox = vm.envAddress("HUB_MAILBOX");
        require(
            expectedMailbox.code.length != 0 && address(PoaManagerHub(payable(hubAddr)).mailbox()) == expectedMailbox
                && PoaManagerHub(payable(hubAddr)).mailbox().localDomain()
                    == vm.parseJsonUint(state, ".homeChain.hubDomain"),
            "Wrong home mailbox"
        );
        address hubOwner = PoaManagerHub(payable(hubAddr)).owner();
        console.log("\nHub owner:", hubOwner);
        console.log("Expected (timelock):", timelock);
        bool hubCheck = hubOwner == timelock && PoaManagerHub(payable(hubAddr)).pendingOwner() == address(0);
        console.log("Hub ownership:", hubCheck ? "PASS" : "FAIL");
        checks++;
        if (hubCheck) passed++;

        // Check PoaManager owner
        address pmOwner = PoaManager(pmAddr).owner();
        console.log("\nPoaManager owner:", pmOwner);
        console.log("Expected (Hub):", hubAddr);
        bool pmCheck = ProtocolCustody.manages(PoaManagerHub(payable(hubAddr)), PoaManager(pmAddr));
        console.log("PoaManager ownership:", pmCheck ? "PASS" : "FAIL");
        checks++;
        if (pmCheck) passed++;

        // Check satellite count

        console.log("\nActive satellites:", PoaManagerHub(payable(hubAddr)).activeSatelliteCount());
        bool satCheck = PoaManagerHub(payable(hubAddr)).activeSatelliteCount() == vm.envUint("NUM_SATELLITES");
        console.log("Has satellites:", satCheck ? "PASS" : "WARNING - none registered");
        checks++;
        if (satCheck) passed++;

        // Check Executor ETH balance
        uint256 execBal = executorAddr.balance;
        console.log("Executor ETH balance:", execBal);
        bool execCheck = execBal > 0;
        console.log("Has Hyperlane funds:", execCheck ? "PASS" : "WARNING - no ETH");
        checks++;
        if (execCheck) passed++;

        // Check both authorities that can register organizations with this paymaster.
        address paymasterAddr = vm.parseJsonAddress(state, ".homeChain.paymasterHub");
        PaymasterHub paymaster = PaymasterHub(payable(paymasterAddr));
        bool authorityCheck = ProtocolGenesis.paymasterAuthorityReady(paymaster, orgDeployerAddr, pmAddr);
        console.log("Paymaster registrar and manager:", authorityCheck ? "PASS" : "FAIL");
        checks++;
        if (authorityCheck) passed++;

        // Check PaymasterHub onboarding config
        address registryAddr = vm.parseJsonAddress(state, ".homeChain.globalAccountRegistry");
        bool onboardingCheck = ProtocolGenesis.onboardingReady(paymaster, registryAddr);
        console.log("Expected registry:", registryAddr);
        console.log("Onboarding config:", onboardingCheck ? "PASS" : "FAIL");
        checks++;
        if (onboardingCheck) passed++;

        // Check solidarity distribution is unpaused
        PaymasterHub.SolidarityFund memory solidarity = paymaster.getSolidarityFund();
        console.log("\nSolidarity balance:", solidarity.balance);
        bool solidarityCheck = solidarity.balance > 0 && !solidarity.distributionPaused;
        console.log("Distribution paused:", solidarity.distributionPaused ? "true" : "false");
        console.log("Solidarity fund:", solidarityCheck ? "PASS" : "FAIL");
        checks++;
        if (solidarityCheck) passed++;

        _verifySatellites(PoaManagerHub(payable(hubAddr)));
        _verifyPinnedGovernance(state, executorAddr);
        _verifyElectorate(state, executorAddr);
        // Summary
        console.log("\n=== Verification Summary ===");
        console.log("Passed:", passed, "/", checks);
        if (passed == checks) {
            console.log("All checks PASSED");
        } else {
            revert("Deployment verification failed");
        }
    }

    function _verifySatellites(PoaManagerHub hub) internal {
        uint256 count = hub.satelliteCount();
        if (count == 0) return;
        uint256 homeFork = vm.activeFork();
        for (uint256 i; i < count; ++i) {
            (uint32 domain, bytes32 remote, bool active) = hub.satellites(i);
            if (!active) continue;
            string memory label = vm.toString(domain);
            string memory state = vm.readFile(string.concat("script/config/satellite-state-", label, ".json"));
            uint32 origin =
                uint32(vm.parseJsonUint(vm.readFile("script/config/main-deploy-state.json"), ".homeChain.hubDomain"));
            vm.createSelectFork(vm.envString(string.concat("SATELLITE_RPC_", label)));
            require(block.chainid == vm.parseJsonUint(state, ".chainId"), "Wrong satellite chain");
            PoaManagerSatellite satellite = PoaManagerSatellite(vm.parseJsonAddress(state, ".satellite"));
            require(
                satellite.mailbox() == vm.envAddress(string.concat("SATELLITE_MAILBOX_", label))
                    && IMailbox(satellite.mailbox()).localDomain() == domain,
                "Wrong satellite mailbox"
            );
            require(remote == bytes32(uint256(uint160(address(satellite)))), "Wrong satellite recipient");
            require(
                satellite.hubDomain() == origin && satellite.hubAddress() == bytes32(uint256(uint160(address(hub)))),
                "Wrong origin"
            );
            address expected = vm.parseJsonAddress(state, ".timelock");
            require(
                satellite.owner() == expected && satellite.pendingOwner() == address(0),
                "Satellite ownership incomplete"
            );
            ProtocolCustody.verify(
                expected,
                vm.envAddress(string.concat("SATELLITE_PROPOSER_", label)),
                vm.envAddress(string.concat("SATELLITE_CANCELLER_", label)),
                vm.envUint(string.concat("SATELLITE_DELAY_", label)),
                vm.envBytes32(string.concat("SATELLITE_TIMELOCK_RUNTIME_HASH_", label))
            );
            require(
                address(satellite.poaManager()) == vm.parseJsonAddress(state, ".poaManager")
                    && satellite.poaManager().owner() == address(satellite),
                "Wrong satellite manager"
            );
            vm.selectFork(homeFork);
        }
    }
}
