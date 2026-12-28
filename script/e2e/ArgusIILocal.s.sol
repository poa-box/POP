// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {OrgDeployer} from "../../src/OrgDeployer.sol";
import {GovernanceFactory} from "../../src/factories/GovernanceFactory.sol";
import {AccessFactory} from "../../src/factories/AccessFactory.sol";
import {ModulesFactory} from "../../src/factories/ModulesFactory.sol";
import {Executor} from "../../src/Executor.sol";
import {MembershipAuthority} from "../../src/MembershipAuthority.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {DirectDemocracyVoting} from "../../src/DirectDemocracyVoting.sol";
import {QuickJoin} from "../../src/QuickJoin.sol";
import {ParticipationToken} from "../../src/ParticipationToken.sol";
import {TaskManager} from "../../src/TaskManager.sol";
import {PaymentManager} from "../../src/PaymentManager.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {UniversalAccountRegistry} from "../../src/UniversalAccountRegistry.sol";
import {AuthorityRouter} from "../../src/AuthorityRouter.sol";
import {MockHats} from "../../test/mocks/MockHats.sol";
import {ArgusLocalConfig} from "../helpers/ArgusLocalConfig.sol";

/// @dev The local fixture never sponsors UserOps. The sole EntryPoint dependency in
///      PaymasterHub initialization is the starting (zero) deposit balance.
contract ArgusLocalEntryPoint {
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

/// @notice Bootstraps a disposable, unfunded POP environment for local CLI/runtime integration.
/// @dev Run only through argus-local.sh, which starts a fresh Anvil on loopback. Test addresses
///      are Anvil's published defaults. No private keys are read, exported or created here.
contract ArgusIILocal is Script {
    address private constant ADMIN = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
    address private constant AGENT_1 = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address private constant AGENT_2 = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    address private constant AGENT_3 = 0x90F79bf6EB2c4f870365E785982E1f101E93b906;
    bytes32 private constant ORG_ID = keccak256("ARGUS-II-LOCAL");

    function run() external {
        require(block.chainid == 31337, "local Anvil only");
        vm.startBroadcast(ADMIN);
        MockHats hats = new MockHats();
        ArgusLocalEntryPoint entry = new ArgusLocalEntryPoint();
        PoaManager manager = new PoaManager(address(0));
        ImplementationRegistry impl = new ImplementationRegistry();
        manager.addContractType("ImplementationRegistry", address(impl));
        ImplementationRegistry implRegistry =
            ImplementationRegistry(_proxy(manager, "ImplementationRegistry", abi.encodeCall(impl.initialize, (ADMIN))));
        manager.updateImplRegistry(address(implRegistry));
        implRegistry.registerImplementation("ImplementationRegistry", "v1", address(impl), true);
        implRegistry.transferOwnership(address(manager));

        manager.addContractType("OrgRegistry", address(new OrgRegistry()));
        manager.addContractType("OrgDeployer", address(new OrgDeployer()));
        manager.addContractType("PaymasterHub", address(new PaymasterHub()));
        manager.addContractType("UniversalAccountRegistry", address(new UniversalAccountRegistry()));
        OrgRegistry registry =
            OrgRegistry(_proxy(manager, "OrgRegistry", abi.encodeCall(OrgRegistry.initialize, (ADMIN, address(hats)))));
        PaymasterHub paymaster = PaymasterHub(
            payable(_proxy(
                    manager,
                    "PaymasterHub",
                    abi.encodeCall(PaymasterHub.initialize, (address(entry), address(hats), address(manager)))
                ))
        );
        UniversalAccountRegistry accounts = UniversalAccountRegistry(
            _proxy(manager, "UniversalAccountRegistry", abi.encodeCall(UniversalAccountRegistry.initialize, (ADMIN)))
        );
        OrgDeployer deployer = OrgDeployer(
            _proxy(
                manager,
                "OrgDeployer",
                abi.encodeCall(
                    OrgDeployer.initialize,
                    (
                        address(new GovernanceFactory()),
                        address(new AccessFactory()),
                        address(new ModulesFactory()),
                        address(manager),
                        address(registry),
                        address(hats),
                        address(paymaster)
                    )
                )
            )
        );
        manager.adminCall(address(paymaster), abi.encodeCall(PaymasterHub.setOrgRegistrar, (address(deployer))));
        registry.transferOwnership(address(deployer));

        // Wire the authority-aware read surface as in a fresh protocol installation.
        manager.addContractType("AuthorityRouter", address(new AuthorityRouter()));
        address router = _proxy(
            manager,
            "AuthorityRouter",
            abi.encodeCall(AuthorityRouter.initialize, (address(hats), address(registry), address(paymaster), ADMIN))
        );
        manager.adminCall(address(registry), abi.encodeCall(OrgRegistry.setHats, (router)));
        manager.adminCall(address(paymaster), abi.encodeCall(PaymasterHub.setHats, (router)));

        manager.addContractType("Executor", address(new Executor()));
        manager.addContractType("MembershipAuthority", address(new MembershipAuthority()));
        manager.addContractType("HybridVoting", address(new HybridVoting()));
        manager.addContractType("DirectDemocracyVoting", address(new DirectDemocracyVoting()));
        manager.addContractType("QuickJoin", address(new QuickJoin()));
        manager.addContractType("ParticipationToken", address(new ParticipationToken()));
        manager.addContractType("TaskManager", address(new TaskManager()));
        manager.addContractType("PaymentManager", address(new PaymentManager()));
        vm.stopBroadcast();

        address[] memory agents = new address[](3);
        agents[0] = AGENT_1;
        agents[1] = AGENT_2;
        agents[2] = AGENT_3;
        for (uint256 i; i < agents.length; ++i) {
            vm.startBroadcast(agents[i]);
            accounts.registerAccount(string.concat("argus-agent-", vm.toString(i + 1)));
            vm.stopBroadcast();
        }

        OrgDeployer.DeploymentParams memory params =
            ArgusLocalConfig.paramsFor(ORG_ID, address(accounts), ADMIN, agents);
        ModulesFactory.ZkEmailConfig memory noInvites;
        vm.startBroadcast(ADMIN);
        // PT is a non-transferable local research award, not payment for donated inference.
        OrgDeployer.DeploymentResult memory r = deployer.deployFullOrgWithIssuanceLimits(
            params, noInvites, OrgDeployer.IssuancePolicy(10 ether, 2 ether, 0)
        );
        vm.stopBroadcast();

        require(Executor(payable(r.executor)).owner() == address(0), "founder still owns executor");
        uint256 seat = registry.getRoleHat(ORG_ID, 0);
        for (uint256 i; i < agents.length; ++i) {
            require(MembershipAuthority(r.membershipAuthority).isMember(seat, agents[i]), "seat missing");
        }

        // This raw file is only a simulation output until the wrapper verifies real chain code.
        string memory key = "argus";
        vm.serializeBytes32(key, "orgId", ORG_ID);
        vm.serializeAddress(key, "authority", r.membershipAuthority);
        vm.serializeAddress(key, "taskManager", r.taskManager);
        vm.serializeAddress(key, "voting", r.hybridVoting);
        vm.serializeAddress(key, "executor", r.executor);
        vm.serializeAddress(key, "token", r.participationToken);
        vm.serializeAddress(key, "registry", address(accounts));
        vm.serializeAddress(key, "deployer", address(deployer));
        vm.serializeAddress(key, "argus_researcher", AGENT_1);
        vm.serializeAddress(key, "argus_critic", AGENT_2);
        string memory raw = vm.serializeAddress(key, "argus_steward", AGENT_3);
        vm.writeJson(raw, "script/e2e/.argus-local-raw.json");
    }

    function _proxy(PoaManager manager, string memory kind, bytes memory data) private returns (address) {
        return address(new BeaconProxy(manager.getBeaconById(keccak256(bytes(kind))), data));
    }
}
