// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {EducationHub} from "../../src/EducationHub.sol";
import {AuthorityRouter} from "../../src/AuthorityRouter.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {IWaveGAdmin} from "../accessv2/UpgradeWaveG.s.sol";

/// @notice Rehearse the registered upgrades and the distinct migration of the installed
/// ERC1967 authority router, whose predecessor has no UUPS or proxy-admin upgrade method.
contract RehearseRegistryAndModules is SecurityCandidateStaging {
    bytes32 private constant EDUCATION = keccak256("EducationHub");
    bytes32 private constant REGISTRY = keccak256("OrgRegistry");
    bytes32 private constant ROUTER = keccak256("AuthorityRouter");
    bytes32 private constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    bytes32 private constant IMPL_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    bytes32 private constant ADMIN_SLOT = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
    AuthorityRouter private constant OLD_ROUTER = AuthorityRouter(0x9591d1e139dcFBe0BA12D6477b85D1035a2417F1);
    address private constant ROUTER_V1 = 0x559477E985A1f111B21B38a726c1e3aE7A169e93;
    address private constant EDUCATION_V5 = 0x986bc3c36EbA0A049FeFe73fA1C252180E17eB2d;
    address private constant REGISTRY_V2 = 0x72b453a3a8Bc71Dc1Ebc558014c08B6485824267;

    struct Route {
        IWaveGAdmin controller;
        PoaManager manager;
        OrgRegistry orgs;
        PaymasterHub pay;
    }

    function run(string calldata file, bytes32 digest)
        external
        returns (uint256 educationProxies, uint256 reboundDomains, bool knownReadersSwitched)
    {
        (educationProxies, reboundDomains, knownReadersSwitched,) = _run(file, digest, false);
    }

    /// @notice Keep a successful replacement in the current fork for the remaining release steps.
    function runWithReplacement(string calldata file, bytes32 digest)
        external
        returns (uint256 educationProxies, uint256 reboundDomains, bool knownReadersSwitched, address replacementRouter)
    {
        return _run(file, digest, true);
    }

    function _run(string calldata file, bytes32 digest, bool retain)
        private
        returns (uint256 educationProxies, uint256 reboundDomains, bool knownReadersSwitched, address replacementRouter)
    {
        vm.activeFork();
        Entry[] memory plan = _plan(file, digest);
        Route memory r = _route();
        bytes32[] memory orgIds = r.orgs.getOrgIds();
        require(orgIds.length != 0, "Empty registry");
        (bytes32 beforeState, uint256 oldCount) = _state(r, orgIds, EDUCATION_V5);
        Entry memory orgEntry = _entry(plan, REGISTRY);
        Entry memory eduEntry = _entry(plan, EDUCATION);
        Entry memory routerEntry = _entry(plan, ROUTER);
        _upgrade(r, orgEntry, REGISTRY_V2, "v2", 0x35e2d277744b702968e1090798de26bdd8aafe5b5a882f64b39a60a126b77ac4);
        _upgrade(r, eduEntry, EDUCATION_V5, "v5", 0x3fd9b554308d1cdd0d1ccf183b1ec336e976e0d725b729ebf8062b0b1e6efd7f);
        _upgrade(r, routerEntry, ROUTER_V1, "v1", 0xdfcd05295a5b4da7f6e5c7702e606cefa507ebec3660e3437f15489aaf440035);
        require(_physical(address(r.orgs)).implementation() == orgEntry.predicted, "Registry proxy stayed on old code");
        (bytes32 afterState, uint256 count) = _state(r, orgIds, eduEntry.predicted);
        require(oldCount == count && count != 0 && afterState == beforeState, "Registry or education state changed");
        educationProxies = count;
        uint256 forkPoint = vm.snapshotState();
        (reboundDomains, knownReadersSwitched, replacementRouter) = _modelReplacement(r, orgIds, routerEntry.predicted);
        if (retain && knownReadersSwitched) return (educationProxies, reboundDomains, true, replacementRouter);
        replacementRouter = address(0);
        require(vm.revertToState(forkPoint), "Router fork restore failed");
        require(
            r.orgs.getHats() == address(OLD_ROUTER) && r.pay.HATS() == address(OLD_ROUTER)
                && _slot(address(OLD_ROUTER), IMPL_SLOT) == ROUTER_V1,
            "Legacy readers not restored"
        );
    }

    function _route() private view returns (Route memory r) {
        bool home = block.chainid == 42161;
        require(home || block.chainid == 100, "Unsupported deployment");
        r.controller =
            IWaveGAdmin(home ? 0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71 : 0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
        r.manager =
            PoaManager(home ? 0xFF585Fae4A944cD173B19158C6FC5E08980b0815 : 0x794fD39e75140ee1545B1B022E5486B7c863789b);
        r.orgs =
            OrgRegistry(home ? 0x7B023B9566b96616D54935AE8De80579c93f62aC : 0x3744b372abc41589226313F2bB1dB3aCAa22A854);
        r.pay = PaymasterHub(
            payable(home ? 0xD6659bCaFAdCB9CC2F57B7aE923c7F1Ca4438a11 : 0xdEf1038C297493c0b5f82F0CDB49e929B53B4108)
        );
        require(
            r.controller.poaManager() == address(r.manager) && r.manager.owner() == address(r.controller)
                && r.controller.owner() == SIGNER && r.orgs.owner() == 0x1Ad59E785E3aec1c53069f78bEcC24EcFE6a5d1c
                && _slot(address(r.orgs), BEACON_SLOT) == r.manager.getBeaconById(REGISTRY),
            "Unexpected custody"
        );
        require(
            address(OLD_ROUTER).codehash == 0xf83adf10f05f94fef4ed0a49925b1677b93b1b2ee0af655887d4d4f6d6937604
                && _slot(address(OLD_ROUTER), IMPL_SLOT) == ROUTER_V1
                && _slot(address(OLD_ROUTER), BEACON_SLOT) == address(0)
                && _slot(address(OLD_ROUTER), ADMIN_SLOT) == address(0) && OLD_ROUTER.admin() == SIGNER
                && OLD_ROUTER.orgRegistry() == address(r.orgs) && OLD_ROUTER.paymasterHub() == address(r.pay)
                && OLD_ROUTER.hats().code.length != 0 && r.pay.HATS() == address(OLD_ROUTER)
                && r.orgs.getHats() == address(OLD_ROUTER),
            "Unexpected direct router or readers"
        );
    }

    function _entry(Entry[] memory plan, bytes32 kind) private pure returns (Entry memory) {
        for (uint256 i; i < plan.length; ++i) {
            if (keccak256(bytes(plan[i].name)) == kind && plan[i].isRegisteredType) return plan[i];
        }
        revert("Missing module candidate");
    }

    function _upgrade(Route memory r, Entry memory entry, address previous, string memory version, bytes32 runtime)
        private
    {
        bytes32 kind = keccak256(bytes(entry.name));
        UpgradeableBeacon root = UpgradeableBeacon(r.manager.getBeaconById(kind));
        require(
            root.owner() == address(r.manager) && root.implementation() == previous && previous.codehash == runtime
                && r.manager.registry().getImplementation(entry.name, version) == previous
                && r.manager.registry().getLatestImplementation(entry.name) == previous,
            "Unexpected registered predecessor"
        );
        Entry[] memory single = new Entry[](1);
        single[0] = entry;
        vm.startPrank(SIGNER);
        _stage(single);
        if (block.chainid == 42161) r.controller.upgradeBeaconLocal(entry.name, entry.predicted, entry.version);
        else r.controller.upgradeBeaconDirect(entry.name, entry.predicted, entry.version);
        vm.stopPrank();
        require(
            root.implementation() == entry.predicted && root.owner() == address(r.manager)
                && r.manager.registry().getLatestImplementation(entry.name) == entry.predicted
                && r.manager.registry().getImplementation(entry.name, entry.version) == entry.predicted,
            "Root switch failed"
        );
    }

    function _state(Route memory r, bytes32[] memory orgIds, address expected)
        private
        returns (bytes32 h, uint256 count)
    {
        require(
            keccak256(abi.encode(r.orgs.getOrgIds())) == keccak256(abi.encode(orgIds)), "Organization inventory changed"
        );
        h = keccak256(abi.encode(r.orgs.owner(), r.orgs.getHats(), r.orgs.totalContracts(), OLD_ROUTER.admin()));
        for (uint256 i; i < orgIds.length; ++i) {
            bytes32 id = orgIds[i];
            (address executor, uint32 contracts_, bool bootstrap, bool exists) = r.orgs.orgOf(id);
            require(exists && executor != address(0), "Unexpected organization");
            uint256 top = r.orgs.getTopHat(id);
            h = keccak256(
                abi.encode(
                    h,
                    id,
                    executor,
                    contracts_,
                    bootstrap,
                    top,
                    r.orgs.getOrgMetadataAdminHat(id),
                    OLD_ROUTER.authorityOf(top)
                )
            );
            // Include the recorded contract tuples and owners behind each registered organization.
            for (uint256 j; j < r.manager.contractTypeCount(); ++j) {
                bytes32 kind = r.manager.typeIds(j);
                address module = r.orgs.proxyOf(id, kind);
                if (module == address(0)) continue;
                (address proxy, address beacon, bool automatic, address moduleOwner) =
                    r.orgs.contractOf(keccak256(abi.encodePacked(id, kind)));
                require(proxy == module, "Module record mismatch");
                h = keccak256(abi.encode(h, kind, proxy, beacon, automatic, moduleOwner));
                if (kind == EDUCATION) {
                    UpgradeableBeacon physical = _physical(proxy);
                    require(
                        address(physical) == beacon && physical.implementation() == expected,
                        "Education physical implementation"
                    );
                    h = keccak256(abi.encode(h, _education(EducationHub(proxy))));
                    if (expected != EDUCATION_V5) {
                        require(EducationHub(proxy).creatorRewardCap() == 0, "Unapproved education cap");
                    }
                    ++count;
                } else if (kind == ROUTER) {
                    require(proxy == address(OLD_ROUTER), "Review per-org router singleton");
                } else if (kind == REGISTRY) {
                    require(proxy == address(r.orgs), "Review per-org registry singleton");
                }
            }
        }
    }

    function _physical(address proxy) private returns (UpgradeableBeacon beacon) {
        beacon = UpgradeableBeacon(_slot(proxy, BEACON_SLOT));
        require(proxy.codehash == address(new BeaconProxy(address(beacon), "")).codehash, "Wrong embedded beacon");
    }

    function _education(EducationHub e) private view returns (bytes32 hash) {
        uint256 n = e.nextModuleId();
        hash = keccak256(
            abi.encode(
                e.executor(),
                e.hats(),
                e.token(),
                e.membershipAuthority(),
                e.paused(),
                e.creatorHatIds(),
                e.memberHatIds(),
                n
            )
        );
        for (uint256 i; i < n; ++i) {
            // Governance may remove a module. Include the full two-word legacy record, including
            // its answer hash and the tombstones hidden by the public getModule getter.
            uint256 slot = uint256(keccak256(abi.encode(i, keccak256("poa.educationhub.storage"))));
            hash = keccak256(
                abi.encode(hash, i, vm.load(address(e), bytes32(slot)), vm.load(address(e), bytes32(slot + 1)))
            );
        }
    }

    function _modelReplacement(Route memory r, bytes32[] memory ids, address candidate)
        private
        returns (uint256 rebound, bool switched, address replacementRouter)
    {
        // The installed ERC1967Proxy delegates to the non-UUPS v1. Check its actual admin path
        // on the fork and confirm that upgrading the registered root left its slot intact.
        vm.prank(OLD_ROUTER.admin());
        (bool upgraded,) =
            address(OLD_ROUTER).call(abi.encodeWithSignature("upgradeToAndCall(address,bytes)", candidate, bytes("")));
        require(
            !upgraded && _slot(address(OLD_ROUTER), IMPL_SLOT) == ROUTER_V1, "Review changed singleton upgrade path"
        );
        AuthorityRouter next = AuthorityRouter(
            address(
                new BeaconProxy(
                    r.manager.getBeaconById(ROUTER),
                    abi.encodeCall(
                        AuthorityRouter.initialize,
                        (OLD_ROUTER.hats(), address(r.orgs), address(r.pay), OLD_ROUTER.admin())
                    )
                )
            )
        );
        require(
            _physical(address(next)).implementation() == candidate && next.admin() == OLD_ROUTER.admin()
                && next.hats() == OLD_ROUTER.hats() && next.orgRegistry() == address(r.orgs)
                && next.paymasterHub() == address(r.pay),
            "Router initialization failed"
        );
        for (uint256 i; i < ids.length; ++i) {
            bytes32 id = ids[i];
            uint256 top = r.orgs.getTopHat(id);
            address bound = OLD_ROUTER.authorityOf(top);
            if (bound != address(0)) {
                (address orgExecutor,,,) = r.orgs.orgOf(id);
                Executor executor = Executor(payable(orgExecutor));
                address governor = executor.allowedCaller();
                if (governor.code.length == 0 || executor.paused()) return (rebound, false, address(0));
                IExecutor.Call[] memory actions = new IExecutor.Call[](1);
                actions[0] =
                    IExecutor.Call(address(next), 0, abi.encodeCall(next.bindAuthority, (id, top >> 224, bound)));
                vm.prank(governor);
                try executor.execute(0, actions) {}
                catch {
                    return (rebound, false, address(0));
                }
                ++rebound;
            }
            require(next.authorityOf(top) == bound, "Router changed an organization binding");
        }
        vm.prank(SIGNER);
        try r.controller.adminCall(address(r.pay), abi.encodeCall(r.pay.setHats, (address(next)))) {}
        catch {
            return (rebound, false, address(0));
        }
        vm.prank(SIGNER);
        try r.controller.adminCall(address(r.orgs), abi.encodeCall(r.orgs.setHats, (address(next)))) {}
        catch {
            return (rebound, false, address(0));
        }
        require(r.pay.HATS() == address(next) && r.orgs.getHats() == address(next), "Known reader migration failed");
        return (rebound, true, address(next));
    }

    function _slot(address target, bytes32 slot) private view returns (address) {
        return address(uint160(uint256(vm.load(target, slot))));
    }
}
