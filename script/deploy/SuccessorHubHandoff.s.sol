// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {IMembershipAuthority} from "../../src/interfaces/IMembershipAuthority.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {BallotPolicy} from "../../src/libs/BallotPolicy.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {ProtocolTimelock, PoaArbitrumHubTimelock} from "../../src/ProtocolTimelock.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";
import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";
import {ProtocolCustody} from "../helpers/ProtocolCustody.sol";
import {GovernorSchedule} from "../helpers/GovernorSchedule.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {ProtocolRouteRelease, ProtocolRouteCutover} from "../upgrades/UpgradeProtocolRoute.s.sol";

/// @dev Read on the local script fork at the verified governor proxy, then restore its proxy code.
contract HandoffBallotReader {
    function find(bytes32 scheduleHash, address timelock, address voter, bool forFinalization)
        external
        view
        returns (uint256 id, bool voted, bool finalized)
    {
        HybridVoting.Layout storage layout;
        bytes32 slot = keccak256("poa.hybridvoting.v2.storage");
        assembly ("memory-safe") { layout.slot := slot }
        id = type(uint256).max;
        uint256 bestRank;
        for (uint256 i; i < layout._proposals.length; ++i) {
            HybridVoting.Proposal storage p = layout._proposals[i];
            if (p.restricted || p.batches.length != 2 || p.batches[0].length != 1 || p.batches[1].length != 0) {
                continue;
            }
            IExecutor.Call storage action = p.batches[0][0];
            if (action.target != timelock || action.value != 0 || keccak256(action.data) != scheduleHash) continue;
            BallotPolicy.Snapshot storage policy = BallotPolicy.layout().snapshots[i];
            if (!policy.binding) continue;
            uint256 rank = 1;
            if (!p.executed) {
                if (block.timestamp <= p.endTimestamp) rank = forFinalization ? 3 : 5;
                else if (policy.expiresAt != 0 && block.timestamp > policy.expiresAt) rank = 2;
                else if (block.timestamp >= policy.executableAfter) rank = forFinalization ? 5 : 4;
                else rank = forFinalization ? 4 : 3;
            }
            // The earliest usable ballot wins within each phase; a stale duplicate cannot hide it.
            if (rank <= bestRank) continue;
            bestRank = rank;
            id = i;
            voted = p.hasVoted[voter];
            finalized = p.executed;
        }
    }
}

/// @notice Optional handoff for the existing Poa org after its reviewed Arbitrum/Gnosis route replacement.
contract SuccessorHubHandoff is ProtocolRouteRelease {
    HybridVoting internal constant GOVERNOR = HybridVoting(0x34aa1bD79a3A5eb5d2B208eb4f091ccF6B1081d5);
    DeterministicDeployer internal constant CREATE3 = DeterministicDeployer(0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);
    bytes32 private constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    bytes32 private constant HYBRID_RUNTIME = 0x53c46115e66868280e67e2236b0ff579629f68c7c93738f4c0dceeddf8654e6d;

    bytes32 private constant EXECUTOR_RUNTIME = 0x16753e8ab9a19909fa3d330ee12f40490497b08575eff81f7ce058aa6578f394;
    bytes32 private constant SWITCHABLE_RUNTIME = 0x5d94f687975533770bcda08a0d85c785d0992d6d162d3595fc83908bb4c27a68;
    bytes32 private constant ROOT_RUNTIME = 0x622db85ee8921a9cb5b87a696140dca7674514aa05ebe8944caccd4da4a152c6;
    address private constant AUTHORITY = 0x348584d47327502e23a372fEA32aAAe9d8D0B55D;
    bytes32 private constant AUTHORITY_RUNTIME = 0xf3193223f4af26f0d1fca593d63ef436c1ceacca872c1428dfbbc539139dd493;

    struct Plan {
        PoaManagerHub hub;
        address satelliteOwner;
        address satelliteNominee;
        ProtocolTimelock timelock;
        uint256 delay;
        bytes32 deploySalt;
        bytes32 operation;
        bytes schedule;
        bytes execute;
    }

    /// @notice Show current authority without a key or transaction.
    function status() public view {
        require(block.chainid == 42161, "Arbitrum One required");
        address controller = HOME.poaManager().owner();
        console2.log("Hub controlling canonical Arbitrum manager", controller);
        console2.log("Owner", PoaManagerHub(payable(controller)).owner());
        console2.log("Pending owner", PoaManagerHub(payable(controller)).pendingOwner());
        if (controller == address(HOME)) console2.log("Legacy route active. Finish route migration before handoff.");
    }

    function _remoteFork() internal virtual returns (uint256) {
        return vm.createFork(vm.envOr("HOME_GNOSIS_RPC", string("https://gnosis-rpc.publicnode.com")));
    }

    function _successor() internal returns (PoaManagerHub hub, address satelliteOwner, address satelliteNominee) {
        require(
            block.chainid == 42161
                && address(HOME).codehash == 0xea5c17ca5577e21f103b76d92752c5980768c4cec96b658757cb564e22e16319,
            "unexpected home"
        );
        require(address(HOME.poaManager()).codehash == MANAGER_HASH, "unexpected manager");
        hub = PoaManagerHub(payable(HOME.poaManager().owner()));
        require(address(hub) != address(HOME) && HOME.paused(), "complete reviewed route migration first");
        require(
            address(hub).codehash == address(_deployHome()).codehash && !hub.paused()
                && hub.activeSatelliteCount() == 1,
            "wrong successor Hub"
        );
        (uint32 domain, bytes32 recipient, bool active) = hub.satellites(0);
        uint256 arb = vm.activeFork();
        vm.selectFork(_remoteFork());
        require(
            block.chainid == 100
                && address(REMOTE).codehash == 0xa462c5db7acab7582c495d67a7cfaabd43ba6a1de541a28aa24d82012e788756
                && address(REMOTE.poaManager()).codehash == MANAGER_HASH && REMOTE.paused(),
            "wrong legacy satellite"
        );
        address current = REMOTE.poaManager().owner();
        require(
            current != address(REMOTE) && current.codehash == address(_deployRemote(address(hub))).codehash
                && !PoaManagerSatellite(current).paused() && active && domain == 100
                && recipient == bytes32(uint256(uint160(current))),
            "incomplete destination cutover"
        );
        satelliteOwner = PoaManagerSatellite(current).owner();
        satelliteNominee = PoaManagerSatellite(current).pendingOwner();
        vm.selectFork(arb);
    }

    function _beacon(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, BEACON_SLOT))));
    }

    function _root(string memory kind, bytes32 runtime) private view returns (UpgradeableBeacon root) {
        root = UpgradeableBeacon(HOME.poaManager().getBeaconById(keccak256(bytes(kind))));
        require(
            address(root).codehash == ROOT_RUNTIME && root.owner() == address(HOME.poaManager())
                && root.implementation().codehash == runtime,
            "unreviewed governance root"
        );
    }

    function _physical(address proxy, string memory kind, bytes32 proxyHash, bytes32 runtime)
        private
        view
        returns (SwitchableBeacon beacon)
    {
        beacon = SwitchableBeacon(_beacon(proxy));
        UpgradeableBeacon root = _root(kind, runtime);
        require(
            proxy.codehash == proxyHash && address(beacon).codehash == SWITCHABLE_RUNTIME
                && beacon.owner() == POA_EXECUTOR && beacon.pendingOwner() == address(0)
                && beacon.mode() == SwitchableBeacon.Mode.Mirror && beacon.mirrorBeacon() == address(root)
                && beacon.implementation() == root.implementation(),
            "unexpected local governance beacon"
        );
    }

    function _governanceChecks() private view returns (RemoteCommand.StateCheck[] memory checks) {
        Executor executor = Executor(payable(POA_EXECUTOR));
        (address pending, uint256 readyAt, uint256 nonce) = executor.pendingCallerChange();
        require(
            executor.owner() == address(0) && pending == address(0) && readyAt == 0
                && executor.allowedCaller() == address(GOVERNOR) && GOVERNOR.executor() == POA_EXECUTOR
                && !GOVERNOR.paused() && !executor.paused() && GOVERNOR.configAdmin() == address(0),
            "unexpected Poa governor or caller"
        );
        require(
            GOVERNOR.membershipAuthority() == AUTHORITY && executor.membershipAuthority() == AUTHORITY
                && IMembershipAuthority(AUTHORITY).executor() == POA_EXECUTOR
                && AUTHORITY.codehash == 0x49086ca11ee6a0e5fa3c77134442ec27aca38656d948aa0c563b79da1c63d5c2
                && _beacon(AUTHORITY) == address(_root("MembershipAuthority", AUTHORITY_RUNTIME)),
            "unexpected membership controller"
        );
        SwitchableBeacon[2] memory beacons;
        beacons[0] = _physical(
            address(GOVERNOR),
            "HybridVoting",
            0xb85cf959915e6d683bfa71674f932e07b7e60ee9d9743d2778ba05ac2291eccb,
            HYBRID_RUNTIME
        );
        beacons[1] = _physical(
            POA_EXECUTOR,
            "Executor",
            0x0ad644912ff40fd43a7c468699d9dab5e2f66a7c95230df08a44c8799fa111c9,
            EXECUTOR_RUNTIME
        );
        // Commit the production selector values into the ballot and recheck on-chain before acceptance completes.
        checks = new RemoteCommand.StateCheck[](21);
        checks[0] =
            _expect(POA_EXECUTOR, executor.pendingCallerChange.selector, abi.encode(address(0), uint256(0), nonce));
        checks[1] = _expect(POA_EXECUTOR, executor.allowedCaller.selector, abi.encode(address(GOVERNOR)));
        checks[2] = _expect(address(GOVERNOR), GOVERNOR.executor.selector, abi.encode(POA_EXECUTOR));
        address authorityBeacon = _beacon(AUTHORITY);
        checks[3] = _expect(
            authorityBeacon, IBeacon.implementation.selector, abi.encode(IBeacon(authorityBeacon).implementation())
        );
        checks[4] = _expect(address(GOVERNOR), GOVERNOR.membershipAuthority.selector, abi.encode(AUTHORITY));
        checks[5] = _expect(POA_EXECUTOR, executor.owner.selector, abi.encode(address(0)));
        checks[6] = _expect(POA_EXECUTOR, executor.paused.selector, abi.encode(false));
        checks[7] = _expect(address(GOVERNOR), GOVERNOR.configAdmin.selector, abi.encode(address(0)));
        checks[8] = _expect(address(GOVERNOR), GOVERNOR.paused.selector, abi.encode(false));
        checks[9] = _expect(POA_EXECUTOR, executor.membershipAuthority.selector, abi.encode(AUTHORITY));
        checks[10] = _expect(AUTHORITY, IMembershipAuthority.executor.selector, abi.encode(POA_EXECUTOR));
        for (uint256 i; i < beacons.length; ++i) {
            SwitchableBeacon beacon = beacons[i];
            uint256 offset = 11 + 5 * i;
            checks[offset] =
                _expect(address(beacon), beacon.implementation.selector, abi.encode(beacon.implementation()));
            checks[offset + 1] = _expect(address(beacon), beacon.owner.selector, abi.encode(POA_EXECUTOR));
            checks[offset + 2] = _expect(address(beacon), beacon.pendingOwner.selector, abi.encode(address(0)));
            checks[offset + 3] =
                _expect(address(beacon), beacon.mirrorBeacon.selector, abi.encode(beacon.mirrorBeacon()));
            checks[offset + 4] =
                _expect(address(beacon), beacon.mode.selector, abi.encode(SwitchableBeacon.Mode.Mirror));
        }
    }

    function _expect(address target, bytes4 selector, bytes memory expectedReturn)
        private
        pure
        returns (RemoteCommand.StateCheck memory)
    {
        return RemoteCommand.StateCheck(target, abi.encodeWithSelector(selector), keccak256(expectedReturn));
    }

    function _plan() internal returns (Plan memory p) {
        (p.hub, p.satelliteOwner, p.satelliteNominee) = _successor();
        p.delay = vm.envOr("HOME_DELAY", uint256(2 days));
        require(p.delay >= 2 days && p.delay <= type(uint64).max, "invalid timelock delay");
        require(
            address(CREATE3).codehash == keccak256(type(DeterministicDeployer).runtimeCode), "wrong CREATE3 runtime"
        );
        p.deploySalt = keccak256(
            abi.encode("Poa executor-only successor Hub timelock v1", block.chainid, p.hub, POA_EXECUTOR, p.delay)
        );
        p.timelock = ProtocolTimelock(payable(CREATE3.computeAddress(p.deploySalt)));
        // A round is explicitly changed only after an earlier decision has failed or been cancelled.
        bytes32 salt = keccak256(abi.encode(p.deploySalt, vm.envOr("HOME_HANDOFF_ROUND", uint256(0))));
        address[] memory targets = new address[](2);
        targets[0] = address(p.timelock);
        targets[1] = address(p.timelock);
        uint256[] memory values = new uint256[](2);
        bytes[] memory calls = new bytes[](2);
        calls[0] = ProtocolCustody.ownershipAcceptance(p.hub, address(p.timelock));
        // Exercise a real owner-only selector atomically after acceptance, preserving the active route.
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(p.hub);
        action.runtimeHash = address(p.hub).codehash;
        action.data = abi.encodeCall(p.hub.setPaused, (false));
        action.returnHash = keccak256("");
        action.beforeChecks = new RemoteCommand.StateCheck[](4);
        action.beforeChecks[0] =
            RemoteCommand.StateCheck(address(p.hub), abi.encodeCall(p.hub.paused, ()), keccak256(abi.encode(false)));
        action.beforeChecks[1] = RemoteCommand.StateCheck(
            address(HOME.poaManager()),
            abi.encodeCall(HOME.poaManager().owner, ()),
            keccak256(abi.encode(address(p.hub)))
        );
        (uint32 domain, bytes32 remote, bool active) = p.hub.satellites(0);
        action.beforeChecks[2] = RemoteCommand.StateCheck(
            address(p.hub),
            abi.encodeWithSignature("satellites(uint256)", 0),
            keccak256(abi.encode(domain, remote, active))
        );
        action.beforeChecks[3] = RemoteCommand.StateCheck(
            address(p.hub), abi.encodeWithSignature("activeSatelliteCount()"), keccak256(abi.encode(uint256(1)))
        );
        action.afterChecks = _governanceChecks();
        calls[1] = abi.encodeCall(p.timelock.callChecked, (action));
        p.operation = keccak256(abi.encode(targets, values, calls, bytes32(0), salt));
        p.schedule = abi.encodeCall(p.timelock.scheduleBatch, (targets, values, calls, bytes32(0), salt, p.delay));
        p.execute = abi.encodeCall(p.timelock.executeBatch, (targets, values, calls, bytes32(0), salt));
    }

    function _controller(Plan memory p) internal {
        address referenceController = address(new PoaArbitrumHubTimelock(p.delay));
        ProtocolCustody.verifyArbitrumHub(address(p.timelock), p.delay, referenceController.codehash);
    }

    function _ready() internal returns (Plan memory p) {
        p = _plan();
        _controller(p);
        require(
            (p.hub.owner() == ADMIN && p.hub.pendingOwner() == address(p.timelock))
                || (p.hub.owner() == address(p.timelock) && p.hub.pendingOwner() == address(0)),
            "nominate reviewed timelock first"
        );
    }

    function _start() internal virtual {
        ReleaseSigner.startBroadcast(vm, ADMIN);
    }

    function _stop() internal virtual {
        vm.stopBroadcast();
    }

    /// @notice Deploy the Poa executor-only controller and nominate it; ownership stays with the incumbent until acceptance.
    function prepare() public {
        Plan memory p = _plan();
        require(p.hub.owner() == ADMIN || p.hub.owner() == address(p.timelock), "unexpected incumbent");
        if (p.hub.owner() == ADMIN) {
            require(
                p.hub.pendingOwner() == POA_EXECUTOR || p.hub.pendingOwner() == address(p.timelock),
                "new nomination needs review"
            );
        }
        if (address(p.timelock).code.length == 0) {
            require(CREATE3.owner() == ADMIN, "wrong CREATE3 deployment authority");
            bytes memory init = abi.encodePacked(type(PoaArbitrumHubTimelock).creationCode, abi.encode(p.delay));
            _start();
            address deployed = CREATE3.deploy(p.deploySalt, init);
            _stop();
            require(deployed == address(p.timelock), "wrong deployment");
        }
        _controller(p);
        if (p.hub.owner() == ADMIN && p.hub.pendingOwner() != address(p.timelock)) {
            _start();
            p.hub.transferOwnership(address(p.timelock));
            _stop();
        }
        require(
            (p.hub.owner() == ADMIN && p.hub.pendingOwner() == address(p.timelock)) || _owned(p), "nomination failed"
        );
        console2.log("Reviewed successor timelock", address(p.timelock));
    }

    function _ballot(Plan memory p, bool forFinalization) internal returns (uint256 id, bool voted, bool finalized) {
        bytes memory original = address(GOVERNOR).code;
        vm.etch(address(GOVERNOR), type(HandoffBallotReader).runtimeCode);
        (id, voted, finalized) = HandoffBallotReader(address(GOVERNOR))
            .find(keccak256(p.schedule), address(p.timelock), ADMIN, forFinalization);
        vm.etch(address(GOVERNOR), original);
    }

    /// @notice Submit a ballot for the exact checked acceptance, or print the existing matching ballot.
    function propose() public {
        Plan memory p = _ready();
        if (_owned(p) || p.timelock.isOperation(p.operation)) return;
        (uint256 id,, bool finalized) = _ballot(p, false);
        require(!finalized, "old ballot closed; review outcome before choosing a new round");
        if (id == type(uint256).max) {
            uint256 min = GovernorSchedule.voteMinutes(address(GOVERNOR), 10);
            uint256 minutes_ = vm.envOr("HOME_VOTE_MINUTES", min);
            require(minutes_ >= min && minutes_ <= GOVERNOR.MAX_DURATION(), "invalid org vote duration");
            IExecutor.Call[][] memory options = new IExecutor.Call[][](2);
            options[0] = new IExecutor.Call[](1);
            options[0][0] = IExecutor.Call(address(p.timelock), 0, p.schedule);
            _start();
            GOVERNOR.createProposal(
                "Transfer successor Hub to Poa governance",
                keccak256(abi.encode(p.hub, p.timelock, POA_EXECUTOR, p.delay, p.operation)),
                uint32(minutes_),
                2,
                options,
                new uint256[](0)
            );
            _stop();
            (id,,) = _ballot(p, false);
            require(id != type(uint256).max, "missing matching proposal");
        }
        console2.log("Exact matching proposal (simulation ID can change before mining)", id);
    }

    /// @notice Read the mined matching ballot, its timing and the queued operation without signing.
    function inspect() external {
        Plan memory p = _ready();
        _printSatellite(p);
        console2.log("Timelock", address(p.timelock));
        console2.log("Operation digest");
        console2.logBytes32(p.operation);
        (uint256 id, bool voted, bool finalized) = _ballot(p, false);
        if (id == type(uint256).max) {
            console2.log("No matching ballot for this round");
            return;
        }
        (uint256 earliest, uint256 expiry) = GovernorSchedule.executionWindow(address(GOVERNOR), id);
        console2.log("Matching mined ballot", id);
        console2.log("Release member already voted", voted);
        console2.log("Finalized", finalized);
        console2.log("Can finalize at (UTC epoch)", earliest);
        if (expiry != 0) console2.log("Ballot execution window ends (UTC epoch)", expiry);
        uint256 readyAt = p.timelock.getTimestamp(p.operation);
        if (readyAt == 1) {
            console2.log("Completed");
        } else if (readyAt == 0 && (finalized || (expiry != 0 && block.timestamp > expiry))) {
            console2.log("No queued handoff. Review the result before selecting a fresh HOME_HANDOFF_ROUND.");
        } else if (readyAt == 0 && block.timestamp > GOVERNOR.proposalEndTimestamp(id)) {
            console2.log("Voting closed. Use schedule() to record the result when executable.");
        }
        if (readyAt > 1) {
            console2.log("Timelock ready at (UTC epoch)", readyAt);
            uint256 deadline = readyAt + p.timelock.EXECUTION_WINDOW();
            console2.log("Timelock expires at (UTC epoch)", deadline);
            if (block.timestamp > deadline) {
                console2.log("Expired. Review before selecting a fresh HOME_HANDOFF_ROUND.");
            }
        }
    }

    /// @notice Cast the release member's affirmative vote on the matched mined payload. Other members vote separately.
    function approve() public {
        Plan memory p = _ready();
        if (_owned(p) || p.timelock.isOperation(p.operation)) return;
        (uint256 id, bool voted, bool finalized) = _ballot(p, false);
        require(id != type(uint256).max && !finalized, "no matching open proposal");
        if (voted) return;
        require(block.timestamp <= GOVERNOR.proposalEndTimestamp(id), "voting closed; use inspect()");
        uint8[] memory idx = new uint8[](1);
        uint8[] memory weight = new uint8[](1);
        weight[0] = 100;
        _start();
        GOVERNOR.vote(id, idx, weight);
        _stop();
    }

    /// @notice After the ballot closes and any org review delay elapses, finalize the vote and confirm it scheduled the operation.
    function schedule() public {
        Plan memory p = _ready();
        if (_owned(p) || p.timelock.isOperation(p.operation)) return;
        (uint256 id,, bool finalized) = _ballot(p, true);
        require(id != type(uint256).max, "no matching ballot to finalize");
        if (finalized) {
            console2.log("Ballot already finalized without a queued handoff. Review before choosing a fresh round.");
            return;
        }
        (uint256 earliest, uint256 expiry) = GovernorSchedule.executionWindow(address(GOVERNOR), id);
        require(
            block.timestamp >= earliest && (expiry == 0 || block.timestamp <= expiry), "outside ballot execution window"
        );
        _start();
        (uint256 winner, bool valid) = GOVERNOR.announceWinner(id);
        _stop();
        if (!valid || winner != 0) {
            require(!p.timelock.isOperation(p.operation), "unexpected queued operation");
            console2.log("Ballot finalized without approval. No handoff queued. Review before choosing a fresh round.");
            return;
        }
        require(p.timelock.isOperationPending(p.operation), "approved handoff was not queued");
        console2.log("Earliest acceptance (UTC epoch)", p.timelock.getTimestamp(p.operation));
    }

    function _owned(Plan memory p) private view returns (bool) {
        return p.hub.owner() == address(p.timelock) && p.hub.pendingOwner() == address(0);
    }

    /// @notice Execute the accepted operation during the target timelock's window.
    function accept() public {
        Plan memory p = _ready();
        if (!_owned(p)) {
            require(p.timelock.isOperationReady(p.operation), "operation not ready");
            require(
                block.timestamp <= p.timelock.getTimestamp(p.operation) + p.timelock.EXECUTION_WINDOW(),
                "acceptance expired; inspect and review a fresh round"
            );
            _start();
            (bool ok, bytes memory reason) = address(p.timelock).call(p.execute);
            _stop();
            if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
        require(p.timelock.isOperationDone(p.operation) && _owned(p), "acceptance not verified");
    }

    /// @notice Verify both chain endpoints, controller roles and actual checked acceptance after mining.
    function verify() public {
        Plan memory p = _ready();
        require(p.timelock.isOperationDone(p.operation) && _owned(p), "governance handoff incomplete");
        console2.log("Verified active successor Hub", address(p.hub));
        console2.log("Controller", address(p.timelock));
        console2.log("Poa voting proposer", POA_EXECUTOR);
        console2.log("Poa cancellation authority", POA_EXECUTOR);
        _printSatellite(p);
    }

    function _printSatellite(Plan memory p) private pure {
        console2.log("Gnosis direct local admin", p.satelliteOwner);
        console2.log("Gnosis pending local admin", p.satelliteNominee);
    }
}

/// @notice Fork-only exercise of the exact operator phases on a migrated route. Omit --broadcast.
contract SimSuccessorHubHandoff is SuccessorHubHandoff {
    function _start() internal override {
        vm.startPrank(ADMIN);
    }

    function _stop() internal override {
        vm.stopPrank();
    }

    function run() public virtual {
        require(vm.isContext(VmSafe.ForgeContext.ScriptDryRun), "fork simulation only");
        vm.activeFork();
        prepare();
        propose();
        approve();
        Plan memory p = _ready();
        (uint256 id,,) = _ballot(p, false);
        (uint256 earliest,) = GovernorSchedule.executionWindow(address(GOVERNOR), id);
        if (vm.getBlockTimestamp() < earliest) vm.warp(earliest);
        schedule();
        uint256 mature = p.timelock.getTimestamp(p.operation);
        if (vm.getBlockTimestamp() < mature) vm.warp(mature);
        accept();
        verify();
    }
}

/// @notice Replays the existing route rehearsal and the full handoff on two disposable forks.
contract ModelSuccessorHubHandoff is SimSuccessorHubHandoff, ProtocolRouteCutover {
    uint256 private homeFork;
    uint256 private remoteFork;

    function _fork(
        string memory setting,
        string memory rpc,
        string memory height,
        string memory queue,
        string memory key
    ) internal override returns (uint256 id) {
        id = super._fork(setting, rpc, height, queue, key);
        if (block.chainid == 42161) homeFork = id;
        else remoteFork = id;
    }

    function _remoteFork() internal view override returns (uint256) {
        return remoteFork;
    }

    function run() public override {
        require(vm.isContext(VmSafe.ForgeContext.ScriptDryRun), "fork simulation only");
        console2.log("MODELED replacement: live queue settlement is an external prerequisite.");
        _rehearse("");
        vm.selectFork(homeFork);
        super.run();
        console2.log("Simulation complete. No live legacy deliveries were cleared.");
    }
}
