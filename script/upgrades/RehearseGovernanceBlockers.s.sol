// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CashOutBridgeAdapter} from "../../src/cashout/CashOutBridgeAdapter.sol";
import {console2} from "forge-std/console2.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ForkHybridBallot} from "./RehearseVotingCutover.s.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {VotingErrors} from "../../src/libs/VotingErrors.sol";
import {DirectDemocracyVoting} from "../../src/DirectDemocracyVoting.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ProtocolTimelock, PoaArbitrumHubTimelock} from "../../src/ProtocolTimelock.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {GovernanceFactory} from "../../src/factories/GovernanceFactory.sol";
import {CashOutRelay} from "../../src/cashout/CashOutRelay.sol";
import {ProtocolCustody} from "../helpers/ProtocolCustody.sol";
import {
    BASE_CCTP_V1_MESSENGER,
    BASE_CCTP_V1_TRANSMITTER,
    ICctpV1TokenMessenger
} from "../cashout/DeployCashOutRelay.s.sol";
import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {IInstalledExecutorController, SimExecutorUpgrade} from "./UpgradeProtocolExecutor.s.sol";
import {CashOutUpgradeBase, CashOutBridgeConfiguration} from "./UpgradeCashOutRelaySecurity.s.sol";

/// @dev Read-only decoder for namespaced ballot records. Used exclusively by the fork script below.
contract ForkBallotRecords {
    struct Record {
        uint256 id;
        bool closedWithoutVotes;
    }

    function inventory(bool hybrid, bool reviewedV14) external view returns (uint256 total, Record[] memory pending) {
        bytes32 slot = hybrid ? keccak256("poa.hybridvoting.v2.storage") : keccak256("poa.directdemocracy.storage");
        HybridVoting.Layout storage hv;
        DirectDemocracyVoting.Layout storage dd;
        assembly ("memory-safe") {
            hv.slot := slot
            dd.slot := slot
        }
        total = hybrid ? hv._proposals.length : dd._proposals.length;
        pending = new Record[](total);
        uint256 count;
        for (uint256 id; id < total; ++id) {
            if (hybrid ? hv._proposals[id].executed : dd._proposals[id].executed) continue;
            IExecutor.Call[][] storage batches = hybrid ? hv._proposals[id].batches : dd._proposals[id].batches;
            for (uint256 i; i < batches.length; ++i) {
                if (batches[i].length == 0) continue;
                pending[count++] = Record(id, hybrid && reviewedV14 && _closedWithoutVotes(hv._proposals[id]));
                break;
            }
        }
        assembly ("memory-safe") { mstore(pending, count) }
    }

    function _closedWithoutVotes(HybridVoting.Proposal storage proposal) private view returns (bool) {
        if (block.timestamp <= proposal.endTimestamp || proposal.voterCount != 0) return false;
        uint256 classes = proposal.classTotalsRaw.length;
        if (classes == 0 || classes != proposal.classesSnapshot.length) return false;
        for (uint256 i; i < classes; ++i) {
            if (proposal.classTotalsRaw[i] != 0) return false;
        }
        return true;
    }
}

contract RehearseGovernorFleet is SecurityCandidateStaging {
    struct Counts {
        uint256 affected;
        uint256 missingAuthority;
        uint256 missingWitnesses;
        uint256 invalidElectorates;
        uint256 unfinalizedBinding;
        uint256 closedWithoutVotes;
        uint256 pendingBinding;
        uint256 directActive;
        uint256 retiredVerified;
        bytes32 lastPendingBallot; // Identifies the ballot when pendingBinding is exactly one.
    }

    struct Fleet {
        OrgRegistry orgs;
        PoaManager manager;
        IInstalledExecutorController controller;
        GovernanceFactory guard;
        address reviewedHybridProxy;
        address hybridCandidate;
        address directCandidate;
    }
    bytes32 private constant BEACON = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    bytes32 private constant HYBRID = keccak256("HybridVoting");
    bytes32 private constant DIRECT = keccak256("DirectDemocracyVoting");

    struct Retirement {
        bytes32 org;
        address hybrid;
        address executor;
    }

    // The six retirements recorded in Wave G on Gnosis. An unrecognized zero-authority
    // governor must go through the ordinary readiness check.
    function _verifiedRetirements(OrgRegistry registry, bytes32[] memory orgs) private returns (bool[] memory retired) {
        retired = new bool[](orgs.length);
        if (block.chainid != 100) return retired;
        Retirement[6] memory approved = [
            Retirement(
                keccak256("test"),
                0x150c21831BB8cCf397EB33deA4315E4DC7818abA,
                0xb92dfeD8C15e2c66c91BfE0491BA9FC158d988B8
            ),
            Retirement(
                keccak256("test2"),
                0xFFe27f0C75E9B0C96D9B41A07D3035F61380c89d,
                0x85021136212c2Ff091d7fbEcfD70F423D3039950
            ),
            Retirement(
                keccak256("test3"),
                0xaB09811a03143C528Bb1C670a52f19F968BEB9c9,
                0x468d11Df44BCD0D784b04A71C1050AE2352B2041
            ),
            Retirement(
                keccak256("tkrjehbcuebc"),
                0xf5331F8FA5a9946e27beFE1D8dE257A8C99AF919,
                0x24eE957d1d030dA096A59Fa196B70D98B3EA8654
            ),
            Retirement(
                keccak256("test5"),
                0x639A22665366c1Ce1D2917e28e31aF3826887128,
                0x82A60EF8dD3B5ef2684d2e98F9c1Ae4D1884B814
            ),
            Retirement(
                keccak256("argus"),
                0xa9209AfAdF721C2a55eC5875CC4716a9F1C5b0b7,
                0x9116BB47EF766cD867151fee8823e662da3bDad9
            )
        ];
        for (uint256 j; j < approved.length; ++j) {
            uint256 matches;
            for (uint256 i; i < orgs.length; ++i) {
                if (orgs[i] == approved[j].org) {
                    ++matches;
                    retired[i] = true;
                }
            }
            require(matches == 1, "retired organization inventory changed");
            _checkRetirement(registry, approved[j]);
        }
    }

    function _checkRetirement(OrgRegistry registry, Retirement memory r) private {
        HybridVoting gov = HybridVoting(r.hybrid);
        Executor executor = Executor(payable(r.executor));
        (address registered,,, bool exists) = registry.orgOf(r.org);
        require(
            exists && registered == r.executor && registry.proxyOf(r.org, HYBRID) == r.hybrid
                && registry.proxyOf(r.org, keccak256("Executor")) == r.executor && gov.executor() == r.executor
                && executor.allowedCaller() == r.hybrid && gov.membershipAuthority() == address(0)
                && executor.membershipAuthority() == address(0),
            "retired governance state changed"
        );
        IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
        options[0] = new IExecutor.Call[](1);
        options[0][0] = IExecutor.Call(r.executor, 0, abi.encodeCall(executor.allowedCaller, ()));
        bytes memory probe = abi.encodeCall(
            gov.createProposal, (bytes("Retirement check"), bytes32(0), 1440, 2, options, new uint256[](0))
        );
        vm.prank(SIGNER);
        (bool ok, bytes memory reason) = r.hybrid.call(probe);
        require(
            !ok && reason.length == 4 && bytes4(reason) == VotingErrors.ZeroAddress.selector,
            "retired creator gate changed"
        );
    }

    function _reviewedHybridProxies(OrgRegistry registry, bytes32[] memory orgs)
        private
        view
        returns (address[] memory known)
    {
        // The verified Wave G v14 facade and linked vote/finalization library. Capture
        // each physical proxy's predecessor before installing candidates on this fork.
        address facade = 0x4c679183EF00d0a3DA41aEf789b320e687bdeA1A;
        address core = 0xA4518008432338Fdf26871c0BCa0681eE5b95A83;
        known = new address[](orgs.length);
        if (
            sha256(facade.code) != 0x31da3b6d12b73e66fd2364990fd548ecb950aadec23e71b5ec88492713e2cdb0
                || sha256(core.code) != 0x6bb384a73e45b3690492d0b0066354f9f82e20969cd0668f9038dacc68283085
        ) return known;
        for (uint256 i; i < orgs.length; ++i) {
            address proxy = registry.proxyOf(orgs[i], HYBRID);
            address physical = address(uint160(uint256(vm.load(proxy, BEACON))));
            if (IBeacon(physical).implementation() == facade) known[i] = proxy;
        }
    }

    function run(string calldata plan, bytes32 digest) external returns (Counts memory c) {
        return _run(plan, digest, false);
    }

    /// @notice Check the staged voting cutover with each organization's actual voting assets.
    /// The voting-only release leaves ParticipationToken on its installed version.
    function checkVotingCutover(string calldata plan, bytes32 digest) external returns (Counts memory c) {
        return _run(plan, digest, true);
    }

    function _run(string calldata plan, bytes32 digest, bool votingOnly) private returns (Counts memory c) {
        vm.activeFork();
        Entry[] memory entries = _plan(plan, digest);
        bool home = block.chainid == 42161;
        Fleet memory f;
        f.orgs =
            OrgRegistry(home ? 0x7B023B9566b96616D54935AE8De80579c93f62aC : 0x3744b372abc41589226313F2bB1dB3aCAa22A854);
        f.controller = IInstalledExecutorController(
            home ? 0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71 : 0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06
        );
        f.manager = PoaManager(f.controller.poaManager());
        require(
            f.controller.owner() == SIGNER && f.manager.owner() == address(f.controller), "unexpected voting custody"
        );
        bytes32[] memory orgs = f.orgs.getOrgIds();
        require(orgs.length != 0, "empty org inventory");
        bytes32 priorVotingConfig;
        if (votingOnly) priorVotingConfig = _votingConfig(f.orgs, orgs);
        _verifiedRetirements(f.orgs, orgs);
        address[] memory reviewed = _reviewedHybridProxies(f.orgs, orgs);
        vm.startPrank(SIGNER);
        if (!votingOnly) _stage(entries);
        uint256 switches;
        for (uint256 i; i < entries.length; ++i) {
            Entry memory e = entries[i];
            bytes32 kind = keccak256(bytes(e.name));
            if (kind == keccak256("GovernanceFactory")) f.guard = GovernanceFactory(e.predicted);
            if (
                kind != HYBRID && kind != DIRECT && kind != keccak256("Executor")
                    && kind != keccak256("MembershipAuthority") && kind != keccak256("ParticipationToken")
            ) continue;
            if (!(votingOnly && kind == keccak256("ParticipationToken"))) {
                if (f.manager.getCurrentImplementationById(kind) != e.predicted) {
                    if (home) f.controller.upgradeBeaconLocal(e.name, e.predicted, e.version);
                    else f.controller.upgradeBeaconDirect(e.name, e.predicted, e.version);
                }
                require(
                    f.manager.getCurrentImplementationById(kind) == e.predicted
                        && f.manager.registry().getImplementation(e.name, e.version) == e.predicted
                        && f.manager.registry().getLatestImplementation(e.name) == e.predicted,
                    "candidate root mismatch"
                );
            }
            if (kind == HYBRID) f.hybridCandidate = e.predicted;
            if (kind == DIRECT) f.directCandidate = e.predicted;
            ++switches;
        }
        vm.stopPrank();
        require(switches == 5 && address(f.guard).code.length != 0, "incomplete voting candidate set");
        if (votingOnly) {
            require(_votingConfig(f.orgs, orgs) == priorVotingConfig, "organization voting settings changed");
        }
        bool[] memory retired = _verifiedRetirements(f.orgs, orgs);
        for (uint256 i; i < orgs.length; ++i) {
            address executor = f.orgs.proxyOf(orgs[i], keccak256("Executor"));
            (address registered,,, bool exists) = f.orgs.orgOf(orgs[i]);
            require(exists && executor != address(0) && registered == executor, "unexpected organization");
            address active = Executor(payable(executor)).allowedCaller();
            require(
                active != address(0)
                    && (active == f.orgs.proxyOf(orgs[i], HYBRID) || active == f.orgs.proxyOf(orgs[i], DIRECT)),
                "unrecognized active governor"
            );
            if (retired[i]) {
                ++c.retiredVerified;
                console2.log("Verified retired governor", active);
            }
            f.reviewedHybridProxy = reviewed[i];
            _inspect(f, orgs[i], executor, true, retired[i], c);
            _inspect(f, orgs[i], executor, false, retired[i], c);
            if (votingOnly && !retired[i]) {
                address activeBeacon = address(uint160(uint256(vm.load(active, BEACON))));
                address activeImpl = IBeacon(activeBeacon).implementation();
                if (activeImpl == f.hybridCandidate || activeImpl == f.directCandidate) {
                    _checkActiveDependencies(f.manager, active, executor);
                }
            }
        }
        console2.log("Organizations", orgs.length);
        console2.log("AffectedGovs", c.affected);
        console2.log("MissingAuthorities", c.missingAuthority);
        console2.log("MissingWitnesses", c.missingWitnesses);
        console2.log("InvalidElectorates", c.invalidElectorates);
        console2.log("UnfinalizedBinding", c.unfinalizedBinding);
        console2.log("ClosedWithoutVotes", c.closedWithoutVotes);
        console2.log("PendingBinding", c.pendingBinding);
        console2.log("ActiveDirectGovernors", c.directActive);
        console2.log("RetiredVerified", c.retiredVerified);
    }

    function _votingConfig(OrgRegistry registry, bytes32[] memory orgs) private view returns (bytes32 digest) {
        for (uint256 i; i < orgs.length; ++i) {
            HybridVoting hybrid = HybridVoting(registry.proxyOf(orgs[i], HYBRID));
            DirectDemocracyVoting direct = DirectDemocracyVoting(registry.proxyOf(orgs[i], DIRECT));
            digest = keccak256(
                abi.encode(
                    digest,
                    orgs[i],
                    hybrid,
                    hybrid.thresholdPct(),
                    hybrid.quorum(),
                    direct,
                    direct.thresholdPct(),
                    direct.quorum()
                )
            );
        }
    }

    function _checkActiveDependencies(PoaManager manager, address governor, address executor) private {
        address auth = HybridVoting(governor).membershipAuthority();
        require(auth != address(0) && auth == Executor(payable(executor)).membershipAuthority(), "authority mismatch");
        address executorBeacon = address(uint160(uint256(vm.load(executor, BEACON))));
        address authorityBeacon = address(uint160(uint256(vm.load(auth, BEACON))));
        require(
            !Executor(payable(executor)).paused()
                && executor.codehash == address(new BeaconProxy(executorBeacon, "")).codehash
                && auth.codehash == address(new BeaconProxy(authorityBeacon, "")).codehash
                && IBeacon(executorBeacon).implementation()
                    == manager.getCurrentImplementationById(keccak256("Executor"))
                && IBeacon(authorityBeacon).implementation()
                    == manager.getCurrentImplementationById(keccak256("MembershipAuthority")),
            "active governor has an incompatible pinned dependency"
        );
    }

    function _inspect(Fleet memory f, bytes32 org, address executor, bool hybrid, bool retired, Counts memory c)
        private
    {
        bytes32 kind = hybrid ? HYBRID : DIRECT;
        address proxy = f.orgs.proxyOf(org, kind);
        require(proxy != address(0), "missing registered governor");
        address beacon = address(uint160(uint256(vm.load(proxy, BEACON))));
        require(
            beacon == f.orgs.getContractBeacon(keccak256(abi.encodePacked(org, kind)))
                && proxy.codehash == address(new BeaconProxy(beacon, "")).codehash,
            "unexpected physical governor"
        );
        if (IBeacon(beacon).implementation() != (hybrid ? f.hybridCandidate : f.directCandidate)) return;
        ++c.affected;
        HybridVoting gov = HybridVoting(proxy); // common getters on both governors
        require(gov.executor() == executor, "unexpected executor");
        uint256 total = gov.proposalsCount();
        bytes memory original = proxy.code;
        vm.etch(proxy, type(ForkBallotRecords).runtimeCode);
        (uint256 checked, ForkBallotRecords.Record[] memory records) =
            ForkBallotRecords(proxy).inventory(hybrid, proxy == f.reviewedHybridProxy);
        vm.etch(proxy, original);
        require(total == checked, "proposal inventory mismatch");
        c.unfinalizedBinding += records.length;
        for (uint256 j; j < records.length; ++j) {
            ForkBallotRecords.Record memory record = records[j];
            if (record.closedWithoutVotes) {
                ++c.closedWithoutVotes;
                console2.log("Closed v14 binding proposal with zero votes and zero power", proxy, record.id);
            } else {
                ++c.pendingBinding;
                c.lastPendingBallot = keccak256(abi.encode(proxy, record.id));
                console2.log("Unfinalized binding proposal requiring reconciliation", proxy, record.id);
            }
        }
        if (retired || Executor(payable(executor)).allowedCaller() != proxy) return;
        address auth = gov.membershipAuthority();
        if (auth == address(0) || auth != Executor(payable(executor)).membershipAuthority() || auth.code.length == 0) {
            ++c.missingAuthority;
            console2.log("Missing matching governance authority", proxy);
            return;
        }
        if (!hybrid) {
            // The checked factory validator supports Hybrid. A Direct governor needs its own voter proof.
            ++c.directActive;
            return;
        }
        address[] memory defaults;
        string memory governorAddress = vm.toString(proxy);
        if (block.chainid == 42161 && org == keccak256("poa")) {
            defaults = new address[](1);
            defaults[0] = SIGNER;
        } else if (block.chainid == 100) {
            string memory hints = vm.readFile("script/config/governance-witnesses.json");
            string memory key = string.concat(".", governorAddress);
            if (vm.keyExistsJson(hints, key)) defaults = vm.parseJsonAddressArray(hints, key);
        }
        address[] memory seats = vm.envOr(string.concat("CUTOVER_WITNESSES_", governorAddress), ",", defaults);
        if (seats.length == 0) {
            ++c.missingWitnesses;
            console2.log("Voter evidence required", proxy);
        } else {
            try f.guard.validateElectorate(proxy, seats) {}
            catch (bytes memory reason) {
                ++c.invalidElectorates;
                console2.log("Electorate validation failed", proxy);
                console2.logBytes(reason);
            }
        }
    }
}

/// @notice Exercises the real Base owner upgrade and its transmitter correction on a disposable fork.
/// Reconciliation of historical orders and provider acceptance are independent release inputs.
contract RehearseBaseTransmitter is CashOutUpgradeBase {
    function run() external {
        vm.activeFork();
        CashOutRelay relay = relayOnBase();
        _checkPredecessor(relay);
        require(
            ICctpV1TokenMessenger(BASE_CCTP_V1_MESSENGER).localMessageTransmitter() == BASE_CCTP_V1_TRANSMITTER,
            "Circle endpoints changed"
        );
        Snapshot memory state = snapshotStorage(relay);
        bool correction = state.transmitter == BASE_CCTP_V1_MESSENGER;
        require(correction || state.transmitter == BASE_CCTP_V1_TRANSMITTER, "unknown transmitter");
        CashOutRelay impl = new CashOutRelay();
        vm.startPrank(state.owner);
        upgrade(relay, state, impl);
        if (correction) relay.setCctpMessageTransmitter(BASE_CCTP_V1_MESSENGER, BASE_CCTP_V1_TRANSMITTER);
        vm.stopPrank();
        require(
            relay.cctpMessageTransmitter() == BASE_CCTP_V1_TRANSMITTER && relay.fundedBridgeExecutor() == address(0),
            "Base transmitter correction failed"
        );
        console2.log("OriginalTransmitter", state.transmitter);
        console2.log("CorrectionRequired", correction ? uint256(1) : uint256(0));
    }
}

/// @notice Exercises a complete checked ownership acceptance through the real Arbitrum Poa governor.
/// A second entry point tests a named target and reviewed admin action against a deployed timelock.
contract RehearseArbitrumTargetHandoff is SimExecutorUpgrade, ForkHybridBallot {
    address private constant POA_EXECUTOR = 0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41;
    address private constant POA_GOVERNOR = 0x34aa1bD79a3A5eb5d2B208eb4f091ccF6B1081d5;
    address private constant HUB = 0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71;

    function rehearseHome() external {
        require(block.chainid == 42161, "Arbitrum required");
        PoaManagerHub legacy = PoaManagerHub(payable(HUB));
        PoaManager manager = legacy.poaManager();
        address activeHub = manager.owner();
        bool migrated = activeHub != HUB;
        if (migrated) {
            require(legacy.paused(), "legacy Hub still active");
            PoaManagerHub referenceHub = new PoaManagerHub(address(manager), address(legacy.mailbox()));
            require(activeHub.codehash == address(referenceHub).codehash, "unexpected successor Hub");
        }
        Ownable2Step target = Ownable2Step(activeHub);
        address original = target.owner();
        address nominee = target.pendingOwner();
        bool reviewed = vm.envOr("HOME_TIMELOCK", address(0)) != address(0);
        ProtocolTimelock controller;
        if (reviewed) {
            controller = ProtocolTimelock(payable(vm.envAddress("HOME_TIMELOCK")));
            uint256 delay = vm.envUint("HOME_DELAY");
            bytes32 expectedHash = vm.envBytes32("HOME_TIMELOCK_RUNTIME_HASH");
            if (vm.envOr("HOME_CANCELLER", POA_EXECUTOR) == POA_EXECUTOR) {
                require(migrated, "complete the successor Hub migration first");
                ProtocolCustody.verifyArbitrumHub(address(controller), delay, expectedHash);
                require(address(new PoaArbitrumHubTimelock(delay)).codehash == expectedHash, "unexpected Hub timelock");
            } else {
                _reviewController(controller, vm.envAddress("HOME_CANCELLER"), delay, expectedHash);
            }
        } else {
            controller = new PoaArbitrumHubTimelock(2 days);
        }
        _executorForBallot();
        bool ready = reviewed && original == address(controller) && nominee == address(0);
        if (original != address(controller)) {
            _accept(target, controller);
        } else {
            // An existing controller can exercise its governor without changing the nominated owner.
            ProtocolTimelock.CheckedCall memory action;
            action.target = activeHub;
            action.runtimeHash = activeHub.codehash;
            action.data = abi.encodeCall(target.owner, ());
            action.returnHash = keccak256(abi.encode(original));
            action.beforeChecks = ProtocolCustody.check(activeHub, action.data, action.returnHash);
            action.afterChecks = action.beforeChecks;
            _throughBallot(controller, abi.encodeCall(controller.callChecked, (action)), "Verify home custody");
            require(target.owner() == original && target.pendingOwner() == nominee, "home custody changed");
        }
        console2.log("HomeOwner", original);
        console2.log("HomeNominee", nominee);
        console2.log("HomeReady", ready ? uint256(1) : uint256(0));
    }

    function _executorForBallot() private {
        address physical =
            address(uint160(uint256(vm.load(POA_EXECUTOR, bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1)))));
        bytes32 activeHash = IBeacon(physical).implementation().codehash;
        bytes32 previousHash = 0x26c032ec40fade8efae386101ac5b0f5efa5da2c9ed9b2a51a86f91e7d5f9742;
        require(
            activeHash == previousHash || activeHash == keccak256(type(Executor).runtimeCode),
            "unsupported executor predecessor"
        );
        require(
            Executor(payable(POA_EXECUTOR)).allowedCaller() == POA_GOVERNOR
                && HybridVoting(POA_GOVERNOR).executor() == POA_EXECUTOR,
            "governance wiring changed"
        );
        if (activeHash == previousHash && Ownable2Step(HUB).owner() == SIGNER) super.run();
    }

    function _reviewController(ProtocolTimelock controller, address guardian, uint256 delay, bytes32 runtimeHash)
        private
    {
        ProtocolCustody.verify(address(controller), POA_EXECUTOR, guardian, delay, runtimeHash);
        require(
            address(controller).codehash == address(new ProtocolTimelock(POA_EXECUTOR, guardian, delay)).codehash,
            "timelock differs from reviewed source"
        );
    }

    function rehearseTarget() external {
        require(block.chainid == 42161, "Arbitrum required");
        _executorForBallot();
        Ownable2Step target = Ownable2Step(vm.envAddress("HANDOFF_TARGET"));
        require(
            address(target).code.length != 0
                && address(target).codehash == vm.envBytes32("HANDOFF_TARGET_RUNTIME_HASH"),
            "target code changed"
        );
        ProtocolTimelock controller = ProtocolTimelock(payable(vm.envAddress("HANDOFF_TIMELOCK")));
        require(vm.envAddress("HANDOFF_PROPOSER") == POA_EXECUTOR, "unexpected target governance proposer");
        _reviewController(
            controller,
            vm.envAddress("HANDOFF_CANCELLER"),
            vm.envUint("HANDOFF_DELAY"),
            vm.envBytes32("HANDOFF_TIMELOCK_RUNTIME_HASH")
        );
        require(
            vm.load(address(target), bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)) == bytes32(0)
                && vm.load(address(target), bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1)) == bytes32(0)
                && vm.load(address(target), bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)) == bytes32(0),
            "separate proxy or admin custody review required"
        );
        bool needsHandoff = target.owner() != address(controller);
        if (needsHandoff) _accept(target, controller);
        require(
            target.owner() == address(controller) && target.pendingOwner() == address(0), "target custody incomplete"
        );
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(target);
        action.runtimeHash = address(target).codehash;
        action.data = vm.envBytes("HANDOFF_PROBE_CALL");
        action.returnHash = vm.envBytes32("HANDOFF_PROBE_RETURN_HASH");
        bytes memory readback = vm.envBytes("HANDOFF_PROBE_READ");
        bytes32 beforeHash = vm.envBytes32("HANDOFF_PROBE_BEFORE_HASH");
        bytes32 afterHash = vm.envBytes32("HANDOFF_PROBE_AFTER_HASH");
        require(
            action.data.length >= 4 && readback.length >= 4 && beforeHash != afterHash, "review a state-changing probe"
        );
        action.beforeChecks = ProtocolCustody.check(address(target), readback, beforeHash);
        action.afterChecks = ProtocolCustody.check(address(target), readback, afterHash);
        (bool correctState, bytes memory observed) = address(target).staticcall(readback);
        require(correctState && keccak256(observed) == beforeHash, "unexpected target starting state");
        address neutral = address(uint160(uint256(keccak256("Poa target probe ordinary account"))));
        require(
            neutral.code.length == 0 && neutral != target.owner() && neutral != controller.governanceGuardian()
                && neutral != POA_EXECUTOR,
            "invalid control account"
        );
        vm.prank(neutral);
        (bool unauthorized,) = address(target).call(action.data);
        require(!unauthorized, "ordinary account could perform reviewed action");
        _throughBallot(controller, abi.encodeCall(controller.callChecked, (action)), "Reviewed protocol operation");
        require(target.owner() == address(controller) && target.pendingOwner() == address(0), "probe changed custody");
        console2.log("TargetNeedsHandoff", needsHandoff ? uint256(1) : uint256(0));
    }

    function _accept(Ownable2Step target, ProtocolTimelock controller) private {
        if (target.pendingOwner() != address(controller)) {
            // The target's incumbent owner must authorize this first step outside the fork.
            address owner = target.owner();
            require(owner != address(0), "target has no nominating owner");
            vm.prank(owner);
            target.transferOwnership(address(controller));
        }
        require(target.pendingOwner() == address(controller), "target did not nominate controller");
        _throughBallot(
            controller, ProtocolCustody.ownershipAcceptance(target, address(controller)), "Accept protocol custody"
        );
        require(
            target.owner() == address(controller) && target.pendingOwner() == address(0), "ownership acceptance failed"
        );
    }

    function _throughBallot(ProtocolTimelock controller, bytes memory payload, string memory title) private {
        bytes32 salt = keccak256(abi.encode("Poa handoff fork", payload, HybridVoting(POA_GOVERNOR).proposalsCount()));
        IExecutor.Call[] memory calls = new IExecutor.Call[](1);
        calls[0] = IExecutor.Call(
            address(controller),
            0,
            abi.encodeCall(
                controller.schedule, (address(controller), 0, payload, bytes32(0), salt, controller.getMinDelay())
            )
        );
        address[] memory witnesses = new address[](1);
        witnesses[0] = SIGNER;
        _ballot(HybridVoting(POA_GOVERNOR), POA_EXECUTOR, SIGNER, witnesses, calls, title);
        bytes32 id = controller.hashOperation(address(controller), 0, payload, bytes32(0), salt);
        require(controller.isOperationPending(id) && !controller.isOperationReady(id), "unexpected timelock state");
        vm.warp(controller.getTimestamp(id) + 1);
        controller.execute(address(controller), 0, payload, bytes32(0), salt);
        require(controller.isOperationDone(id), "timelock did not execute");
    }
}

/// @notice Apply the reviewed upgraded relay and the exact production adapter configuration in one fork.
contract RehearseVerifiedCashOutAdapter is CashOutBridgeConfiguration {
    function run() external {
        vm.activeFork();
        CashOutRelay relay = relayOnBase();
        _checkPredecessor(relay);
        Snapshot memory beforeUpgrade = snapshot(relay);
        CashOutRelay implementation = new CashOutRelay();
        vm.prank(beforeUpgrade.owner);
        upgrade(relay, beforeUpgrade, implementation);
        configureReviewedAdapter(relay, snapshot(relay), true);
        _proveDelivery(relay);
    }

    function _proveDelivery(CashOutRelay relay) private {
        address adapter = relay.fundedBridgeExecutor();
        require(adapter == vm.envAddress("CASHOUT_EXPECTED_ADAPTER"), "unexpected adapter address for signed callback");
        bytes memory callback = vm.envBytes("CASHOUT_PROVIDER_SIGNED_CALLBACK");
        require(bytes4(callback) == CashOutBridgeAdapter.executeData.selector, "wrong delivery selector");
        bytes memory arguments = new bytes(callback.length - 4);
        for (uint256 i; i < arguments.length; ++i) {
            arguments[i] = callback[i + 4];
        }
        (bytes32 id, uint256[] memory amounts, address[] memory tokens,) =
            abi.decode(arguments, (bytes32, uint256[], address[], bytes));
        require(
            id != bytes32(0) && !relay.isDeliveryProcessed(id) && amounts.length == 1 && amounts[0] > 0
                && tokens.length == 1 && tokens[0] == relay.usdc(),
            "invalid reviewed delivery"
        );
        IERC20 token = IERC20(relay.usdc());
        address provider = CashOutBridgeAdapter(adapter).executor();
        address recipient = vm.envAddress("CASHOUT_PROBE_DEPOSITOR");
        require(recipient != address(0), "missing delivery depositor");
        vm.recordLogs();
        vm.startPrank(provider);
        require(token.approve(adapter, amounts[0]), "USDC approval failed");
        (bool ok, bytes memory reason) = adapter.call(callback);
        vm.stopPrank();
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        require(relay.isDeliveryProcessed(id) && token.allowance(provider, adapter) == 0, "delivery not settled");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (
                log.emitter == address(relay) && log.topics.length == 3
                    && log.topics[0] == keccak256("CashOutDeposited(address,bytes32,uint256,bytes32)")
                    && log.topics[1] == bytes32(uint256(uint160(recipient))) && log.topics[2] == id
                    && abi.decode(log.data, (uint256)) == amounts[0]
            ) return;
        }
        revert("missing successful escrow deposit");
    }
}
