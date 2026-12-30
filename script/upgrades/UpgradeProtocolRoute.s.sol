// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {LibString} from "solady/utils/LibString.sol";
import {LibSort} from "solady/utils/LibSort.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";
import {IMailbox} from "../../src/crosschain/interfaces/IHyperlane.sol";

import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";
import {LegacyGnosisReceiverSeal, LegacyGnosisSealAddress} from "./LegacyGnosisReceiverSeal.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";

interface IRouteFeeQuote {
    function quoteDispatch(uint32 destination, bytes32 recipient, bytes calldata message)
        external
        view
        returns (uint256);
}

interface ILegacyRouteMailbox {
    function delivered(bytes32 messageId) external view returns (bool);
}

/// @dev Existing Wave G managers and their registries remain in place. These wrappers take
/// ownership at construction from msg.sender, so stage by direct creation from the incumbent owner.
abstract contract ProtocolRouteRelease is Script {
    address internal constant ADMIN = 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9;
    PoaManagerHub internal constant HOME = PoaManagerHub(payable(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71));
    PoaManagerSatellite internal constant REMOTE = PoaManagerSatellite(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
    address internal constant POA_EXECUTOR = 0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41;
    bytes32 internal constant MANAGER_HASH = 0xcb0db1370cd6336585c28579963d44e29fc698cff4a82728b4adb638441e0883;

    function _homeIdentity() internal view {
        require(
            block.chainid == 42161
                && address(HOME).codehash == 0xea5c17ca5577e21f103b76d92752c5980768c4cec96b658757cb564e22e16319,
            "unexpected home wrapper"
        );
        require(
            address(HOME.poaManager()).codehash == MANAGER_HASH && HOME.mailbox().localDomain() == 42161,
            "home manager or mailbox"
        );
    }

    function _home() internal view {
        _homeIdentity();
        require(
            HOME.owner() == ADMIN && HOME.pendingOwner() == POA_EXECUTOR && HOME.poaManager().owner() == address(HOME),
            "home custody"
        );
        require(HOME.activeSatelliteCount() == 1, "review route set");
        for (uint256 i; i < HOME.satelliteCount(); ++i) {
            (uint32 domain, bytes32 receiver, bool active) = HOME.satellites(i);
            if (active) {
                require(
                    domain == 100 && receiver == bytes32(uint256(uint160(address(REMOTE)))),
                    "unexpected legacy receiver"
                );
            }
        }
    }

    function _remoteIdentity() internal view {
        require(
            block.chainid == 100
                && address(REMOTE).codehash == 0xa462c5db7acab7582c495d67a7cfaabd43ba6a1de541a28aa24d82012e788756,
            "unexpected remote wrapper"
        );
        require(
            address(REMOTE.poaManager()).codehash == MANAGER_HASH && IMailbox(REMOTE.mailbox()).localDomain() == 100,
            "remote manager or mailbox"
        );
        require(
            REMOTE.hubDomain() == 42161 && REMOTE.hubAddress() == bytes32(uint256(uint160(address(HOME)))),
            "legacy origin"
        );
    }

    function _remote() internal view {
        _remoteIdentity();
        require(
            REMOTE.owner() == ADMIN && REMOTE.pendingOwner() == address(0)
                && REMOTE.poaManager().owner() == address(REMOTE),
            "remote custody"
        );
    }

    function _deployHome() internal returns (PoaManagerHub) {
        return new PoaManagerHub(address(HOME.poaManager()), address(HOME.mailbox()));
    }

    function _deployRemote(address home) internal returns (PoaManagerSatellite) {
        return new PoaManagerSatellite(address(REMOTE.poaManager()), REMOTE.mailbox(), 42161, home);
    }

    function _checkHome(PoaManagerHub replacement) internal {
        require(
            address(replacement) != address(HOME) && address(replacement).codehash == address(_deployHome()).codehash,
            "home runtime or immutable mismatch"
        );
        require(
            replacement.owner() == ADMIN && replacement.pendingOwner() == address(0) && !replacement.paused()
                && replacement.satelliteCount() == 0,
            "home candidate state"
        );
    }

    function _checkRemote(PoaManagerSatellite replacement, address home) internal {
        require(
            address(replacement) != address(REMOTE)
                && address(replacement).codehash == address(_deployRemote(home)).codehash,
            "remote runtime or immutable mismatch"
        );
        require(
            replacement.owner() == ADMIN && replacement.pendingOwner() == address(0) && !replacement.paused(),
            "remote candidate state"
        );
    }
}

/// @notice Stage a home wrapper first. To stage Gnosis, prove the actual staged home at a pinned Arbitrum block.
/// Only the constructor is broadcast. Stage with the production compiler and the incumbent signing account.
contract StageProtocolRoute is ProtocolRouteRelease {
    function run() external returns (address candidate) {
        if (block.chainid == 42161) {
            _home();
            candidate = vm.envOr("ROUTE_NEW_HOME", address(0));
            if (candidate == address(0)) {
                ReleaseSigner.startBroadcast(vm, ADMIN);
                candidate = address(_deployHome());
                vm.stopBroadcast();
            }
            _checkHome(PoaManagerHub(payable(candidate)));
        } else {
            _remote();
            address home = vm.envAddress("ROUTE_NEW_HOME");
            uint256 fork = vm.activeFork();
            vm.createSelectFork(vm.envOr("ROUTE_HOME_RPC", string("arbitrum")), vm.envUint("ROUTE_HOME_BLOCK"));
            _home();
            _checkHome(PoaManagerHub(payable(home)));
            vm.selectFork(fork);
            candidate = vm.envOr("ROUTE_NEW_REMOTE", address(0));
            if (candidate == address(0)) {
                ReleaseSigner.startBroadcast(vm, ADMIN);
                candidate = address(_deployRemote(home));
                vm.stopBroadcast();
            }
            _checkRemote(PoaManagerSatellite(candidate), home);
        }
        console2.log("Reviewed staged wrapper", candidate);
    }
}

/// @dev Canonical source dispatches and payloads for the three outstanding historical commands.
abstract contract LegacyRouteMessages is ProtocolRouteRelease {
    struct Dispatch {
        bytes32 id;
        bytes32 transaction;
        uint64 height;
        uint32 nonce;
        string name;
        address requested;
        bool registration;
    }

    function _messages() internal pure returns (Dispatch[3] memory m) {
        m[0] = Dispatch(
            0xbc692f58b1b0d8ee0731a056243f9f91ee37a23b7d9c00524411ef2685335381,
            0xc61f1bb0b3c1817980f33409f1de05f82b8ce58dca211c3100a944da7defc9f7,
            447439926,
            2428997,
            "QuickJoin",
            0x8cB2753414485341C049176D21C4ba25c4E603CB,
            false
        );
        m[1] = Dispatch(
            0x88ebc17d59b0fe9c7f8cee5071c2a04f673bf63be1cf55e15a9e903258abea94,
            0x230bdd44c9ba0731fff437a0b6edb4006273a38631e1cadd086c7c6b173e0bd4,
            447439929,
            2428998,
            "OrgDeployer",
            0x88f905a0Bc6Fb709ce18d611cA5A15a8df844d19,
            false
        );
        m[2] = Dispatch(
            0x83bb4226c18564437ea5432c524b33d3184efe9be7cc70ce1f74daeabe7c691a,
            0xc4a02e6fbaa16c566fc988131e1dc86638ea3e481356e5a171758a10557dd16e,
            476969068,
            2466686,
            "ZkEmailInvites",
            0x275d4B3c42A3eAE3758E90e8BF276c012c849d2E,
            true
        );
    }

    function _verifyDispatch(Dispatch memory m) internal {
        bytes32 sender = bytes32(uint256(uint160(address(HOME))));
        bytes32 receiver = bytes32(uint256(uint160(address(REMOTE))));
        bytes memory body = m.registration
            ? abi.encode(uint8(2), m.name, m.requested)
            : abi.encode(uint8(1), m.name, m.requested, "v2");
        bytes32 id = keccak256(abi.encodePacked(uint8(3), m.nonce, uint32(42161), sender, uint32(100), receiver, body));
        require(id == m.id, "reviewed command mismatch");
        bytes32[] memory topics = new bytes32[](4);
        topics[0] = keccak256("Dispatch(address,uint32,bytes32,bytes)");
        topics[1] = sender;
        topics[2] = bytes32(uint256(100));
        topics[3] = receiver;
        address mailbox = address(HOME.mailbox());
        Vm.EthGetLogs[] memory sent = vm.eth_getLogs(m.height, m.height, mailbox, topics);
        require(
            sent.length == 1 && !sent[0].removed && sent[0].emitter == mailbox && sent[0].blockNumber == m.height
                && sent[0].transactionHash == m.transaction && keccak256(abi.decode(sent[0].data, (bytes))) == id,
            "source dispatch mismatch"
        );
        topics = new bytes32[](2);
        topics[0] = keccak256("DispatchId(bytes32)");
        topics[1] = id;
        Vm.EthGetLogs[] memory ids = vm.eth_getLogs(m.height, m.height, mailbox, topics);
        require(
            ids.length == 1 && !ids[0].removed && ids[0].emitter == mailbox && ids[0].transactionHash == m.transaction
                && ids[0].blockHash == sent[0].blockHash && ids[0].topics[1] == id,
            "source DispatchId mismatch"
        );
    }

    function _checkRetirementCommands() internal {
        Dispatch[3] memory messages = _messages();
        for (uint256 i; i < messages.length; ++i) {
            _verifyDispatch(messages[i]);
        }
    }
}

/// @notice Inspect the three historical commands without approving retirement or sending a transaction.
contract ReviewLegacyRouteMessages is LegacyRouteMessages {
    function run() external {
        _homeIdentity();
        console2.log("Legacy Arbitrum Hub paused", HOME.paused());
        console2.log("Arbitrum manager owner", HOME.poaManager().owner());
        Dispatch[3] memory messages = _messages();
        for (uint256 i; i < messages.length; ++i) {
            _verifyDispatch(messages[i]);
        }

        vm.createSelectFork(vm.envOr("ROUTE_REMOTE_RPC", string("gnosis")));
        _remoteIdentity();
        console2.log("Gnosis block", block.number);
        console2.log("Legacy Gnosis Satellite paused", REMOTE.paused());
        console2.log("Gnosis manager owner", REMOTE.poaManager().owner());
        for (uint256 i; i < messages.length; ++i) {
            _report(messages[i]);
        }
    }

    function _report(Dispatch memory m) private view {
        PoaManager manager = REMOTE.poaManager();
        bytes32 typeId = keccak256(bytes(m.name));
        address beacon = address(manager.beacons(typeId));
        ImplementationRegistry registry = manager.registry();
        console2.log(m.name, m.registration ? "register v1" : "upgrade to v2");
        console2.log("  Hyperlane ID", vm.toString(m.id));
        console2.log("  Delivered", ILegacyRouteMailbox(REMOTE.mailbox()).delivered(m.id));
        console2.log("  Requested Gnosis implementation", m.requested);
        console2.log("  Requested implementation code bytes", m.requested.code.length);
        console2.log("  Installed beacon", beacon);
        if (beacon != address(0)) {
            console2.log("  Installed implementation", manager.getCurrentImplementationById(typeId));
            console2.log("  Registry latest", registry.getLatestImplementation(m.name));
        }
        try registry.getImplementation(m.name, m.registration ? "v1" : "v2") returns (address registered) {
            console2.log("  Registered at requested version", registered);
        } catch (bytes memory reason) {
            require(
                keccak256(reason) == keccak256(abi.encodeWithSelector(ImplementationRegistry.VersionUnknown.selector)),
                "unexpected registry error"
            );
            console2.log("  Requested version absent from registry");
        }
    }
}

/// @notice Rehearse the two-chain wrapper cutover using the same stage constructors and ordered
/// calls. Pausing the old home and allowing already dispatched messages to settle are separate
/// production steps. Local forks do not attest the off-chain queue or relay any messages.
abstract contract ProtocolRouteCutover is LegacyRouteMessages {
    struct ChainCall {
        uint256 chainId;
        address target;
        bytes data;
    }

    /// @dev The original preparation path still requires delivery of every command.
    function _retireThree() internal pure virtual returns (bool) {
        return false;
    }

    function _rehearse(string memory queue)
        internal
        returns (address newHome, address newRemote, ChainCall[] memory calls)
    {
        uint256 homeFork = _fork("ROUTE_HOME_RPC", "arbitrum", "ROUTE_HOME_BLOCK", queue, ".sourceBlockHash");
        _home();
        newHome = vm.envOr("ROUTE_NEW_HOME", address(0));
        newRemote = vm.envOr("ROUTE_NEW_REMOTE", address(0));
        if (bytes(queue).length != 0) {
            require(newHome != address(0) && newRemote != address(0), "stage both wrappers first");
            if (_retireThree()) {
                _checkRetirementSource(queue);
            }
            require(
                HOME.paused() && vm.parseJsonAddress(queue, ".sourceMailbox") == address(HOME.mailbox()),
                "source freeze"
            );
        }
        require((newHome == address(0)) == (newRemote == address(0)), "supply both staged addresses");
        if (newHome == address(0)) {
            vm.startPrank(ADMIN);
            newHome = address(_deployHome());
            vm.stopPrank();
        }
        PoaManagerHub hub = PoaManagerHub(payable(newHome));
        _checkHome(hub);
        uint256 remoteFork = _fork("ROUTE_REMOTE_RPC", "gnosis", "ROUTE_REMOTE_BLOCK", queue, ".destinationBlockHash");
        _remote();
        if (bytes(queue).length != 0) {
            require(vm.parseJsonAddress(queue, ".destinationMailbox") == REMOTE.mailbox(), "wrong destination mailbox");
            bytes32[] memory ids = vm.parseJsonBytes32Array(queue, ".messageIds");
            if (_retireThree()) {
                _checkFinalized(vm.envUint("ROUTE_REMOTE_BLOCK"));
                require(REMOTE.paused(), "freeze legacy receiver first");
                _checkRetirementDestination(ids);
            } else {
                _checkLegacyDeliveries(ids, new bytes32[](0));
            }
        }
        if (newRemote == address(0)) {
            vm.startPrank(ADMIN);
            newRemote = address(_deployRemote(newHome));
            vm.stopPrank();
        }
        PoaManagerSatellite satellite = PoaManagerSatellite(newRemote);
        _checkRemote(satellite, newHome);
        bool retiring = _retireThree();
        address seal = LegacyGnosisSealAddress.predict(newRemote);
        calls = new ChainCall[](retiring ? 8 : 6);
        calls[0] = ChainCall(42161, address(HOME), abi.encodeCall(HOME.setPaused, (true)));
        calls[1] = ChainCall(100, address(REMOTE), abi.encodeCall(REMOTE.setPaused, (true)));
        calls[2] = ChainCall(100, address(REMOTE), abi.encodeCall(REMOTE.transferPoaManagerOwnership, (newRemote)));
        uint256 homeStep = 3;
        if (retiring) {
            require(seal.codehash == keccak256(type(LegacyGnosisReceiverSeal).runtimeCode), "stage reviewed seal first");
            calls[3] = ChainCall(100, address(REMOTE), abi.encodeCall(REMOTE.transferOwnership, (seal)));
            calls[4] = ChainCall(100, seal, abi.encodeCall(LegacyGnosisReceiverSeal.seal, ()));
            homeStep = 5;
        }
        calls[homeStep] = ChainCall(42161, newHome, abi.encodeCall(hub.registerSatellite, (100, newRemote)));
        calls[homeStep + 1] = ChainCall(42161, newHome, abi.encodeCall(hub.transferOwnership, (POA_EXECUTOR)));
        calls[homeStep + 2] =
            ChainCall(42161, address(HOME), abi.encodeCall(HOME.transferPoaManagerOwnership, (newHome)));
        for (uint256 i; i < calls.length; ++i) {
            ChainCall memory action = calls[i];
            vm.selectFork(action.chainId == 42161 ? homeFork : remoteFork);
            vm.prank(ADMIN);
            (bool ok, bytes memory reason) = action.target.call(action.data);
            if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
        (uint32 domain, bytes32 recipient, bool active) = hub.satellites(0);
        require(
            HOME.paused() && HOME.pendingOwner() == POA_EXECUTOR && hub.pendingOwner() == POA_EXECUTOR
                && hub.poaManager().owner() == newHome && hub.activeSatelliteCount() == 1 && active && domain == 100
                && recipient == bytes32(uint256(uint160(newRemote))),
            "home cutover failed"
        );
        vm.selectFork(remoteFork);
        require(REMOTE.paused() && satellite.poaManager().owner() == newRemote, "remote cutover failed");
        if (retiring) {
            require(REMOTE.owner() == seal && REMOTE.pendingOwner() == address(0), "old receiver not sealed");
            _checkRetirementDestination(vm.parseJsonBytes32Array(queue, ".messageIds"));
        }
        _testDispatch(homeFork, remoteFork, hub, satellite);
    }

    function _checkLegacyDeliveries(bytes32[] memory ids, bytes32[] memory retired) private view {
        require(ids.length >= 71, "incomplete legacy inventory");
        bytes32[] memory historical = new bytes32[](71);
        for (uint256 i; i < historical.length; ++i) {
            historical[i] = ids[i];
        }
        require(
            sha256(abi.encodePacked(historical)) == 0xf6f64aeabbfdb2b38bcf57a52105770514af88402504aa0107e6215fe376d32a,
            "historical message set"
        );
        _checkReportedDeliveries(ILegacyRouteMailbox(REMOTE.mailbox()), ids, retired);
    }

    function _checkReportedDeliveries(ILegacyRouteMailbox mailbox, bytes32[] memory ids, bytes32[] memory retired)
        internal
        view
    {
        LibSort.sort(ids);
        uint256 skipped;
        for (uint256 i; i < ids.length; ++i) {
            require(i == 0 || ids[i] != ids[i - 1], "duplicate delivery");
            bool mustBeDelivered = true;
            for (uint256 j; j < retired.length; ++j) {
                if (ids[i] == retired[j]) mustBeDelivered = false;
            }
            require(mailbox.delivered(ids[i]) == mustBeDelivered, "unexpected legacy delivery status");
            if (!mustBeDelivered) ++skipped;
        }
        require(skipped == retired.length, "retired command missing from inventory");
    }

    function _retiredIds() private pure returns (bytes32[] memory ids) {
        Dispatch[3] memory commands = _messages();
        ids = new bytes32[](commands.length);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = commands[i].id;
        }
    }

    function _checkRetirementSet(bytes32[] memory pending) internal pure {
        bytes32[] memory reviewed = _retiredIds();
        LibSort.sort(pending);
        LibSort.sort(reviewed);
        require(keccak256(abi.encode(pending)) == keccak256(abi.encode(reviewed)), "wrong retirement set");
    }

    function _checkFinalized(uint256 height) internal {
        // On Arbitrum NUMBER returns an L1 height; use the ArbSys arbBlockNumber() precompile.
        // The Gnosis read executes creation code NUMBER; MSTORE(0); RETURN(0,32) in eth_call.
        require(block.chainid == 100 || block.chainid == 42161, "wrong finality domain");
        string memory params = block.chainid == 42161
            ? '[{"to":"0x0000000000000000000000000000000000000064","data":"0xa3b1b31d"},"finalized"]'
            : '[{"data":"0x4360005260206000f3"},"finalized"]';
        bytes memory result = vm.rpc("eth_call", params);
        require(result.length == 32 && height <= abi.decode(result, (uint256)), "unfinalized retirement snapshot");
    }

    /// @dev The first 71 command IDs are anchored separately. Independently match the remaining IDs
    /// to filtered source Dispatch logs up through the report's finalized scan boundary.
    function _checkRetirementSource(string memory queue) internal {
        uint256 through = vm.parseJsonUint(queue, ".scannedThroughSourceBlock");
        bytes32 expected = vm.parseJsonBytes32(queue, ".scannedThroughSourceBlockHash");
        _checkFinalized(through);
        bytes memory byNumber =
            vm.rpc("eth_getBlockByNumber", string.concat('["', LibString.toMinimalHexString(through), '",false]'));
        bytes memory byHash = vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(expected), '",false]'));
        require(byNumber.length > 32 && keccak256(byNumber) == keccak256(byHash), "source scan hash");
        _checkRetirementCommands();
        bytes32[] memory ids = vm.parseJsonBytes32Array(queue, ".messageIds");
        uint256 size = vm.envOr("ROUTE_LOG_BLOCK_RANGE", uint256(1000000));
        require(size > 0 && size <= 1000000, "invalid route log range");
        bytes32[] memory topics = new bytes32[](4);
        topics[0] = keccak256("Dispatch(address,uint32,bytes32,bytes)");
        topics[1] = bytes32(uint256(uint160(address(HOME))));
        topics[2] = bytes32(uint256(100));
        topics[3] = bytes32(uint256(uint160(address(REMOTE))));
        uint256 index = 71;
        address mailbox = address(HOME.mailbox());
        for (uint256 lo = 527215386; lo <= through; lo += size) {
            uint256 hi = lo + size - 1;
            if (hi > through) hi = through;
            Vm.EthGetLogs[] memory logs = vm.eth_getLogs(lo, hi, mailbox, topics);
            require(logs.length < 1000, "reduce route log range");
            for (uint256 j; j < logs.length; ++j) {
                Vm.EthGetLogs memory event_ = logs[j];
                require(
                    !event_.removed && event_.emitter == mailbox && event_.blockNumber >= lo && event_.blockNumber <= hi
                        && keccak256(abi.encode(event_.topics)) == keccak256(abi.encode(topics)),
                    "unexpected source log"
                );
                _matchSourceDispatch(ids, index++, event_.data);
            }
        }
        require(index == ids.length, "source dispatch inventory mismatch");
    }

    function _matchSourceDispatch(bytes32[] memory ids, uint256 index, bytes memory logData) internal pure {
        require(
            index < ids.length && keccak256(abi.decode(logData, (bytes))) == ids[index], "unreported source dispatch"
        );
    }

    function _checkRetirementDestination(bytes32[] memory ids) internal view {
        _remoteIdentity();
        _checkLegacyDeliveries(ids, _retiredIds());
        _checkRetirementModules();
    }

    function _checkRetirementModules() internal view {
        PoaManager manager = REMOTE.poaManager();
        ImplementationRegistry registry = manager.registry();
        require(
            address(manager) == 0x794fD39e75140ee1545B1B022E5486B7c863789b
                && address(registry) == 0x72c16812aE2a6819F4d0D9E432A3818712fa5c63
                && address(registry).codehash == 0xcb6bb22cf0d4a118bcc26cf30cd1a214b098d1df591bbbadc58a459204d8b78b
                && registry.owner() == address(manager),
            "unexpected Gnosis registry"
        );
        bytes32 beaconSlot = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
        address registryRoot = address(uint160(uint256(vm.load(address(registry), beaconSlot))));
        require(registryRoot == 0x1Db2a05A5E019300cD0dcba91185c488e3C01b4d, "unexpected registry root");
        _checkRoot(
            manager,
            "ImplementationRegistry",
            registryRoot,
            0x7b3f73210a5e36a58fc92decc22410c5cf0f558e4041965978ac19478b2f0ae2
        );
        Dispatch[3] memory historical = _messages();
        _checkSupersession(
            manager,
            registry,
            historical[0],
            "v10",
            0x0a164962bDc5A05457CE646aBE4521dc08E48a9B,
            0xafaef42ead9044655df033e20ae5c2f40c0b20f5b389c4d54442ef24e10c5820
        );
        _checkSupersession(
            manager,
            registry,
            historical[1],
            "v21",
            0x2f48EB6Ed3D6C37bF8858c39a32262867ba67293,
            0x913c6be26e9659051aafeb839e860dc219928d1198397b0921355b04768b6ded
        );
        _checkSupersession(
            manager,
            registry,
            historical[2],
            "v-zkemail-5",
            0x0EE150105A3B124df40aaB116Ddab53c57567Ff5,
            0xef5307d62c07726f7d37a0a0f90131446c0e0799d113771c82016e6aa71c549f
        );
    }

    function _checkRoot(PoaManager manager, string memory name, address root, bytes32 implementationHash)
        private
        view
        returns (address impl)
    {
        require(
            manager.getBeaconById(keccak256(bytes(name))) == root
                && root.codehash == 0x622db85ee8921a9cb5b87a696140dca7674514aa05ebe8944caccd4da4a152c6
                && UpgradeableBeacon(root).owner() == address(manager),
            "unexpected live module root"
        );
        impl = UpgradeableBeacon(root).implementation();
        require(impl.codehash == implementationHash, "unexpected active implementation");
    }

    function _checkSupersession(
        PoaManager manager,
        ImplementationRegistry registry,
        Dispatch memory old,
        string memory currentVersion,
        address root,
        bytes32 implementationHash
    ) private view {
        address active = _checkRoot(manager, old.name, root, implementationHash);
        require(
            active != old.requested && registry.getImplementation(old.name, currentVersion) == active
                && registry.getLatestImplementation(old.name) == active,
            "superseding version changed"
        );
        if (old.registration) {
            require(registry.getImplementation(old.name, "v1") == old.requested, "registration not preserved");
        } else {
            require(old.requested.code.length == 0, "review newly deployed historical candidate");
            try registry.getImplementation(old.name, "v2") returns (address) {
                revert("review newly registered v2");
            } catch (bytes memory reason) {
                require(
                    keccak256(reason)
                        == keccak256(abi.encodeWithSelector(ImplementationRegistry.VersionUnknown.selector)),
                    "unexpected registry error"
                );
            }
        }
    }

    function _fork(
        string memory setting,
        string memory fallbackRpc,
        string memory height,
        string memory queue,
        string memory hashKey
    ) internal virtual returns (uint256) {
        string memory rpc = vm.envOr(setting, fallbackRpc);
        uint256 number = vm.envUint(height);
        uint256 fork = vm.createSelectFork(rpc, number);
        if (bytes(queue).length != 0) {
            bytes32 expected = vm.parseJsonBytes32(queue, hashKey);
            // Compare full RPC headers. Arbitrum's EVM BLOCKHASH uses L1 block numbering.
            bytes memory byNumber =
                vm.rpc("eth_getBlockByNumber", string.concat('["', LibString.toMinimalHexString(number), '",false]'));
            bytes memory byHash = vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(expected), '",false]'));
            require(byNumber.length > 32 && keccak256(byNumber) == keccak256(byHash), "queue snapshot hash");
        }
        return fork;
    }

    function _ownerRead(PoaManager manager, address expectedOwner)
        private
        view
        returns (RemoteCommand.Action memory action)
    {
        action.kind = 3;
        action.target = address(manager);
        action.runtimeHash = MANAGER_HASH;
        action.data = abi.encodeWithSignature("owner()");
        action.returnHash = keccak256(abi.encode(expectedOwner));
        action.beforeChecks = new RemoteCommand.StateCheck[](1);
        action.beforeChecks[0] = RemoteCommand.StateCheck(address(manager), action.data, action.returnHash);
        action.afterChecks = action.beforeChecks;
        require(manager.owner() == expectedOwner, "ownership probe");
    }

    // Dispatch through the real source mailbox on its fork, then inject those exact bytes at
    // the destination mailbox boundary on its fork. This never calls a live relayer or its ISM.
    function _testDispatch(uint256 homeFork, uint256 remoteFork, PoaManagerHub hub, PoaManagerSatellite satellite)
        private
    {
        RemoteCommand.Action memory remote = _ownerRead(satellite.poaManager(), address(satellite));
        vm.selectFork(homeFork);
        uint64 deadline = uint64(block.timestamp + 7 days);
        RemoteCommand.Envelope memory envelope = RemoteCommand.Envelope(100, address(satellite), 1, deadline, remote);
        bytes memory body = abi.encode(RemoteCommand.VERSION, envelope);
        bytes32 recipient = bytes32(uint256(uint160(address(satellite))));
        address originMailbox = address(hub.mailbox());
        vm.prank(address(hub));
        uint256 fee = IRouteFeeQuote(originMailbox).quoteDispatch(100, recipient, body);
        RemoteCommand.Destination[] memory destinations = new RemoteCommand.Destination[](1);
        destinations[0] = RemoteCommand.Destination(0, 100, address(satellite), fee, remote);
        RemoteCommand.Release memory release = RemoteCommand.Release(
            42161, address(hub), deadline, _ownerRead(hub.poaManager(), address(hub)), destinations
        );
        vm.prank(ADMIN);
        hub.executeReviewed{value: fee}(release);
        bytes32 stream = RemoteCommand.stream(remote);
        bytes32 key = keccak256(abi.encode(uint32(100), recipient, stream));
        require(hub.dispatchedDigest(key, 1) == keccak256(body), "fork dispatch digest");
        vm.selectFork(remoteFork);
        address mailbox = satellite.mailbox();
        vm.prank(mailbox);
        satellite.handle(42161, bytes32(uint256(uint160(address(hub)))), body);
        require(satellite.appliedSequence(stream) == 1, "fork delivery sequence");
    }
}

/// @notice Runs only on local forks. Simulated constructor addresses are unsuitable for signing.
contract RehearseProtocolRoute is ProtocolRouteCutover {
    function run() external returns (address newHome, address newRemote) {
        (newHome, newRemote,) = _rehearse("");
    }
}

/// @notice Return unsigned cutover calls after the incumbent freezes the old home and the
/// complete legacy mailbox inventory at finalized blocks has been independently reviewed.
contract PrepareProtocolRoute is ProtocolRouteCutover {
    function run(string memory file, bytes32 digest) public returns (ChainCall[] memory calls) {
        string memory queue = vm.readFile(file);
        require(sha256(bytes(queue)) == digest, "queue digest mismatch");
        bool drained = vm.parseJsonBool(queue, ".drained");
        bytes32[] memory pending = vm.parseJsonBytes32Array(queue, ".pendingIds");
        if (_retireThree()) {
            require(!drained, "inconsistent retirement inventory");
            _checkRetirementSet(pending);
        } else {
            require(drained && pending.length == 0, "legacy route not drained");
        }
        require(
            vm.parseJsonUint(queue, ".sourceDomain") == 42161 && vm.parseJsonUint(queue, ".destinationDomain") == 100
                && vm.parseJsonAddress(queue, ".hub") == address(HOME)
                && vm.parseJsonAddress(queue, ".satellite") == address(REMOTE),
            "wrong route"
        );
        require(
            vm.parseJsonUint(queue, ".sourceBlock") >= 527215385
                && vm.parseJsonUint(queue, ".scannedFromSourceBlock") == 0
                && vm.parseJsonUint(queue, ".scannedThroughSourceBlock") >= vm.envUint("ROUTE_HOME_BLOCK")
                && vm.parseJsonUint(queue, ".sourceBlock") == vm.envUint("ROUTE_HOME_BLOCK")
                && vm.parseJsonUint(queue, ".destinationBlock") == vm.envUint("ROUTE_REMOTE_BLOCK"),
            "wrong queue snapshot"
        );
        (,, calls) = _rehearse(queue);
    }
}

/// @notice Produce unsigned cutover calls for the three superseded commands on the frozen route.
/// Their mailbox flags remain false after the retired receiver loses manager authority and is permanently sealed.
contract PrepareProtocolRouteWithThreeRetirements is PrepareProtocolRoute {
    function _retireThree() internal pure override returns (bool) {
        return true;
    }
}
