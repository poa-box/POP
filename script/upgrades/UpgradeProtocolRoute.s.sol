// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {LibString} from "solady/utils/LibString.sol";
import {LibSort} from "solady/utils/LibSort.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";
import {IMailbox} from "../../src/crosschain/interfaces/IHyperlane.sol";

import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";
import {PoaManager} from "../../src/PoaManager.sol";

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

    function _home() internal view {
        require(
            block.chainid == 42161
                && address(HOME).codehash == 0xea5c17ca5577e21f103b76d92752c5980768c4cec96b658757cb564e22e16319,
            "unexpected home wrapper"
        );
        require(
            HOME.owner() == ADMIN && HOME.pendingOwner() == POA_EXECUTOR && HOME.poaManager().owner() == address(HOME)
                && address(HOME.poaManager()).codehash == MANAGER_HASH && HOME.mailbox().localDomain() == 42161,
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

    function _remote() internal view {
        require(
            block.chainid == 100
                && address(REMOTE).codehash == 0xa462c5db7acab7582c495d67a7cfaabd43ba6a1de541a28aa24d82012e788756,
            "unexpected remote wrapper"
        );
        require(
            REMOTE.owner() == ADMIN && REMOTE.pendingOwner() == address(0)
                && REMOTE.poaManager().owner() == address(REMOTE)
                && address(REMOTE.poaManager()).codehash == MANAGER_HASH
                && IMailbox(REMOTE.mailbox()).localDomain() == 100,
            "remote custody"
        );
        require(
            REMOTE.hubDomain() == 42161 && REMOTE.hubAddress() == bytes32(uint256(uint160(address(HOME)))),
            "legacy origin"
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
            vm.startBroadcast(ADMIN);
            candidate = address(_deployHome());
            vm.stopBroadcast();
            _checkHome(PoaManagerHub(payable(candidate)));
        } else {
            _remote();
            address home = vm.envAddress("ROUTE_NEW_HOME");
            uint256 fork = vm.activeFork();
            vm.createSelectFork(vm.envOr("ROUTE_HOME_RPC", string("arbitrum")), vm.envUint("ROUTE_HOME_BLOCK"));
            _home();
            _checkHome(PoaManagerHub(payable(home)));
            vm.selectFork(fork);
            vm.startBroadcast(ADMIN);
            candidate = address(_deployRemote(home));
            vm.stopBroadcast();
            _checkRemote(PoaManagerSatellite(candidate), home);
        }
    }
}

/// @notice Rehearse the two-chain wrapper cutover using the same stage constructors and ordered
/// calls. Pausing the old home and allowing already dispatched messages to settle are separate
/// production steps. Local forks do not attest the off-chain queue or relay any messages.
abstract contract ProtocolRouteCutover is ProtocolRouteRelease {
    struct ChainCall {
        uint256 chainId;
        address target;
        bytes data;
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
            _checkLegacyDeliveries(vm.parseJsonBytes32Array(queue, ".messageIds"));
        }
        if (newRemote == address(0)) {
            vm.startPrank(ADMIN);
            newRemote = address(_deployRemote(newHome));
            vm.stopPrank();
        }
        PoaManagerSatellite satellite = PoaManagerSatellite(newRemote);
        _checkRemote(satellite, newHome);
        calls = new ChainCall[](6);
        calls[0] = ChainCall(42161, address(HOME), abi.encodeCall(HOME.setPaused, (true)));
        calls[1] = ChainCall(100, address(REMOTE), abi.encodeCall(REMOTE.setPaused, (true)));
        calls[2] = ChainCall(100, address(REMOTE), abi.encodeCall(REMOTE.transferPoaManagerOwnership, (newRemote)));
        calls[3] = ChainCall(42161, newHome, abi.encodeCall(hub.registerSatellite, (100, newRemote)));
        calls[4] = ChainCall(42161, newHome, abi.encodeCall(hub.transferOwnership, (POA_EXECUTOR)));
        calls[5] = ChainCall(42161, address(HOME), abi.encodeCall(HOME.transferPoaManagerOwnership, (newHome)));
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
        _testDispatch(homeFork, remoteFork, hub, satellite);
    }

    function _checkLegacyDeliveries(bytes32[] memory ids) private view {
        require(ids.length >= 71, "incomplete legacy inventory");
        bytes32[] memory historical = new bytes32[](71);
        for (uint256 i; i < historical.length; ++i) {
            historical[i] = ids[i];
        }
        require(
            sha256(abi.encodePacked(historical)) == 0xf6f64aeabbfdb2b38bcf57a52105770514af88402504aa0107e6215fe376d32a,
            "historical message set"
        );
        LibSort.sort(ids);
        ILegacyRouteMailbox mailbox = ILegacyRouteMailbox(REMOTE.mailbox());
        for (uint256 i; i < ids.length; ++i) {
            require((i == 0 || ids[i] != ids[i - 1]) && mailbox.delivered(ids[i]), "duplicate or unresolved delivery");
        }
    }

    function _fork(
        string memory setting,
        string memory fallbackRpc,
        string memory height,
        string memory queue,
        string memory hashKey
    ) private returns (uint256) {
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
    function run(string calldata file, bytes32 digest) external returns (ChainCall[] memory calls) {
        string memory queue = vm.readFile(file);
        require(sha256(bytes(queue)) == digest && vm.parseJsonBool(queue, ".drained"), "legacy route not drained");
        require(vm.parseJsonBytes32Array(queue, ".pendingIds").length == 0, "pending legacy deliveries");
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
