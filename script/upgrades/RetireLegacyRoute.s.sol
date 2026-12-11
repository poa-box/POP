// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {LibString} from "solady/utils/LibString.sol";
import {PrepareProtocolRouteWithThreeRetirements} from "./UpgradeProtocolRoute.s.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";
import {LegacyGnosisReceiverSeal, LegacyGnosisSealAddress} from "./LegacyGnosisReceiverSeal.sol";

/// @notice Native release steps for the three reviewed obsolete Arbitrum to Gnosis messages.
/// Stage both wrappers first. The inventory for the custody-changing steps must be from after both freezes.
/// Keep the old home and Gnosis receiver quiescent until verification. The Gnosis seal is irreversible.
contract RetireLegacyRoute is PrepareProtocolRouteWithThreeRetirements {
    DeterministicDeployer private constant CREATE3 = DeterministicDeployer(0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);

    struct Route {
        PoaManagerHub home;
        PoaManagerSatellite remote;
        LegacyGnosisReceiverSeal seal;
        uint256 homeFork;
        uint256 remoteFork;
    }

    function _current(uint256 localChain) private returns (Route memory p) {
        require(block.chainid == localChain, "wrong broadcast chain");
        p.home = PoaManagerHub(payable(vm.envAddress("ROUTE_NEW_HOME")));
        p.remote = PoaManagerSatellite(vm.envAddress("ROUTE_NEW_REMOTE"));
        p.seal = LegacyGnosisReceiverSeal(LegacyGnosisSealAddress.predict(address(p.remote)));
        if (localChain == 42161) {
            p.homeFork = vm.activeFork();
            p.remoteFork = vm.createFork(vm.envOr("ROUTE_REMOTE_RPC", string("gnosis")));
        } else {
            p.remoteFork = vm.activeFork();
            p.homeFork = vm.createFork(vm.envOr("ROUTE_HOME_RPC", string("arbitrum")));
        }
    }

    function _sealCode(Route memory p) private view {
        require(
            address(p.seal).codehash == keccak256(type(LegacyGnosisReceiverSeal).runtimeCode), "stage reviewed seal"
        );
    }

    function _staged(Route memory p) private {
        vm.selectFork(p.homeFork);
        _home();
        _checkHome(p.home);
        vm.selectFork(p.remoteFork);
        _remote();
        _checkRemote(p.remote, address(p.home));
    }

    /// @notice Deploy the inert receiver custodian. This step gives it no authority.
    function stageSeal() external {
        Route memory p = _current(100);
        _staged(p);
        if (address(p.seal).code.length == 0) {
            require(
                address(CREATE3).codehash == keccak256(type(DeterministicDeployer).runtimeCode)
                    && CREATE3.owner() == ADMIN,
                "review CREATE3 owner"
            );
            _startRelease();
            address deployed = CREATE3.deploy(
                LegacyGnosisSealAddress.salt(address(p.remote)), type(LegacyGnosisReceiverSeal).creationCode
            );
            vm.stopBroadcast();
            require(deployed == address(p.seal), "wrong seal deployment");
        }
        _sealCode(p);
        console2.log("Reviewed Gnosis retirement seal", address(p.seal));
    }

    function _startRelease() private {
        string memory from = string.concat('["', vm.toString(ADMIN), '","');
        bytes memory latest = vm.rpc("eth_getTransactionCount", string.concat(from, 'latest"]'));
        bytes memory pending = vm.rpc("eth_getTransactionCount", string.concat(from, 'pending"]'));
        require(keccak256(latest) == keccak256(pending), "wait for pending release transactions");
        ReleaseSigner.startBroadcast(vm, ADMIN);
    }

    /// @notice Freeze new legacy dispatches after verifying the stage on both chains.
    function freezeHome() external {
        Route memory p = _current(42161);
        _staged(p);
        _checkRetirementModules();
        _sealCode(p);
        vm.selectFork(p.homeFork);
        if (!HOME.paused()) {
            _startRelease();
            HOME.setPaused(true);
            vm.stopBroadcast();
        }
        require(HOME.paused(), "home freeze failed");
    }

    /// @notice Freeze the old receiver after the source freeze reaches consensus finality.
    function freezeRemote() external {
        Route memory p = _current(100);
        _staged(p);
        _checkRetirementModules();
        _sealCode(p);
        vm.selectFork(p.homeFork);
        require(HOME.paused(), "freeze legacy home first");
        _finalizedRead(address(HOME), abi.encodeCall(HOME.paused, ()), abi.encode(true));
        vm.selectFork(p.remoteFork);
        if (!REMOTE.paused()) {
            _startRelease();
            REMOTE.setPaused(true);
            vm.stopBroadcast();
        }
        require(REMOTE.paused(), "receiver freeze failed");
    }

    function _finalizedRead(address target, bytes memory callData, bytes memory expected) private {
        bytes memory result = vm.rpc(
            "eth_call",
            string.concat('[{"to":"', vm.toString(target), '","data":"', vm.toString(callData), '"},"finalized"]')
        );
        require(keccak256(result) == keccak256(expected), "wait for finalized prerequisite");
    }

    // Use the RPC height; Arbitrum's EVM block.number may be the L1 number.
    function _tip() private returns (uint256 tip) {
        bytes memory raw = vm.rpc("eth_blockNumber", "[]");
        require(raw.length != 0 && raw.length <= 32, "invalid RPC height");
        for (uint256 i; i < raw.length; ++i) {
            tip = (tip << 8) | uint8(raw[i]);
        }
    }

    function _continuousFreeze(uint256 pin, bytes32 hash, address wrapper, bool home) private {
        // The broadcast --rpc-url and the historical archive may be different providers.
        bytes memory byNumber =
            vm.rpc("eth_getBlockByNumber", string.concat('["', LibString.toMinimalHexString(pin), '",false]'));
        bytes memory byHash = vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(hash), '",false]'));
        require(byNumber.length > 32 && keccak256(byNumber) == keccak256(byHash), "live RPC snapshot mismatch");
        uint256 tip = _tip();
        require(tip >= pin, "RPC behind reviewed snapshot");
        bytes32[] memory pause = new bytes32[](1);
        pause[0] = keccak256("PauseSet(bool)");
        bytes32[] memory dispatch = new bytes32[](2);
        dispatch[0] = keccak256("Dispatch(address,uint32,bytes32,bytes)");
        dispatch[1] = bytes32(uint256(uint160(wrapper)));
        for (uint256 from = pin + 1; from <= tip;) {
            uint256 through = tip - from > 4095 ? from + 4095 : tip;
            Vm.EthGetLogs[] memory logs = vm.eth_getLogs(from, through, wrapper, pause);
            for (uint256 i; i < logs.length; ++i) {
                require(!logs[i].removed && abi.decode(logs[i].data, (bool)), "legacy route reopened since review");
            }
            if (home) {
                require(
                    vm.eth_getLogs(from, through, address(HOME.mailbox()), dispatch).length == 0,
                    "legacy dispatch after snapshot"
                );
            }
            from = through + 1;
        }
    }

    function _checkHomeProgress(Route memory p) private {
        _homeIdentity();
        require(HOME.paused() && HOME.owner() == ADMIN && HOME.pendingOwner() == POA_EXECUTOR, "legacy home changed");
        address managerOwner = HOME.poaManager().owner();
        bool moved = managerOwner == address(p.home);
        require(moved || managerOwner == address(HOME), "home manager owner changed");
        if (!moved) _home();
        require(
            address(p.home) != address(HOME) && address(p.home).codehash == address(_deployHome()).codehash
                && p.home.owner() == ADMIN && !p.home.paused(),
            "unreviewed successor home"
        );
        if (p.home.satelliteCount() == 0) {
            require(
                !moved && p.home.activeSatelliteCount() == 0 && p.home.pendingOwner() == address(0),
                "home steps out of order"
            );
            return;
        }
        (uint32 domain, bytes32 receiver, bool active) = p.home.satellites(0);
        require(
            p.home.satelliteCount() == 1 && p.home.activeSatelliteCount() == 1 && domain == 100
                && receiver == bytes32(uint256(uint160(address(p.remote)))) && active,
            "unexpected new route"
        );
        require(
            p.home.pendingOwner() == POA_EXECUTOR || (!moved && p.home.pendingOwner() == address(0)),
            "unexpected successor nominee"
        );
    }

    function _checkRemoteProgress(Route memory p) private {
        _remoteIdentity();
        _checkRemote(p.remote, address(p.home));
        _sealCode(p);
        bool moved = REMOTE.poaManager().owner() == address(p.remote);
        require(REMOTE.paused() && (moved || REMOTE.poaManager().owner() == address(REMOTE)), "legacy receiver changed");
        if (REMOTE.owner() == address(p.seal)) {
            require(moved && REMOTE.pendingOwner() == address(0), "sealed out of order");
        } else {
            require(
                REMOTE.owner() == ADMIN
                    && (REMOTE.pendingOwner() == address(0) || (moved && REMOTE.pendingOwner() == address(p.seal))),
                "legacy receiver authority changed"
            );
        }
    }

    function _checked(uint256 localChain, string memory file, bytes32 digest) private returns (Route memory p) {
        p = _current(localChain);
        // Rebuild the actual unsigned plan on the original finalized forks at every phase, even on retries.
        run(file, digest);
        string memory inventory = vm.readFile(file);
        vm.selectFork(p.homeFork);
        _checkHomeProgress(p);
        _continuousFreeze(
            vm.envUint("ROUTE_HOME_BLOCK"), vm.parseJsonBytes32(inventory, ".sourceBlockHash"), address(HOME), true
        );
        vm.selectFork(p.remoteFork);
        _checkRemoteProgress(p);
        _continuousFreeze(
            vm.envUint("ROUTE_REMOTE_BLOCK"),
            vm.parseJsonBytes32(inventory, ".destinationBlockHash"),
            address(REMOTE),
            false
        );
        _checkRetirementDestination(vm.parseJsonBytes32Array(inventory, ".messageIds"));
        // The new home cannot acquire any route or manager rights before the destination is sealed.
        if (REMOTE.owner() != address(p.seal)) {
            vm.selectFork(p.homeFork);
            require(
                p.home.satelliteCount() == 0 && HOME.poaManager().owner() == address(HOME),
                "unexpected partial migration"
            );
        }
        vm.selectFork(localChain == 42161 ? p.homeFork : p.remoteFork);
    }

    /// @notice Move only the canonical Gnosis manager to the verified staged successor.
    function cutoverRemote(string memory file, bytes32 digest) external {
        Route memory p = _checked(100, file, digest);
        if (REMOTE.poaManager().owner() == address(REMOTE)) {
            _startRelease();
            REMOTE.transferPoaManagerOwnership(address(p.remote));
            vm.stopBroadcast();
        }
        require(REMOTE.poaManager().owner() == address(p.remote), "remote manager handoff failed");
    }

    /// @notice IRREVERSIBLE. Permanently lock the old receiver in its paused state after manager transfer.
    function sealRemote(string memory file, bytes32 digest) external {
        Route memory p = _checked(100, file, digest);
        require(REMOTE.poaManager().owner() == address(p.remote), "move Gnosis manager first");
        _finalizedRead(address(REMOTE.poaManager()), abi.encodeWithSignature("owner()"), abi.encode(address(p.remote)));
        if (REMOTE.owner() != address(p.seal)) {
            if (REMOTE.pendingOwner() == address(0)) {
                _startRelease();
                REMOTE.transferOwnership(address(p.seal));
                vm.stopBroadcast();
            }
            _startRelease();
            p.seal.seal();
            vm.stopBroadcast();
        }
        require(
            REMOTE.owner() == address(p.seal) && REMOTE.pendingOwner() == address(0) && REMOTE.paused(),
            "seal incomplete"
        );
    }

    function _requireSealed(Route memory p) private {
        vm.selectFork(p.remoteFork);
        require(REMOTE.owner() == address(p.seal), "seal legacy receiver first");
        _finalizedRead(address(REMOTE), abi.encodeCall(REMOTE.owner, ()), abi.encode(address(p.seal)));
        vm.selectFork(p.homeFork);
    }

    /// @notice After Gnosis finality, register the only successor destination, nominate the Poa Executor and hand over the manager.
    function cutoverHome(string memory file, bytes32 digest) external {
        Route memory p = _checked(42161, file, digest);
        _requireSealed(p);
        if (p.home.satelliteCount() == 0) {
            _startRelease();
            p.home.registerSatellite(100, address(p.remote));
            vm.stopBroadcast();
        }
        if (p.home.pendingOwner() == address(0)) {
            _startRelease();
            p.home.transferOwnership(POA_EXECUTOR);
            vm.stopBroadcast();
        }
        if (HOME.poaManager().owner() == address(HOME)) {
            _startRelease();
            HOME.transferPoaManagerOwnership(address(p.home));
            vm.stopBroadcast();
        }
        _checkHomeProgress(p);
        require(HOME.poaManager().owner() == address(p.home), "home handoff incomplete");
    }

    /// @notice Check finalized manager custody, permanent receiver seal, route state and continued obsolescence.
    function verify(string memory file, bytes32 digest) external {
        Route memory p = _checked(42161, file, digest);
        _requireSealed(p);
        require(HOME.poaManager().owner() == address(p.home), "home handoff incomplete");
        _finalizedRead(address(HOME.poaManager()), abi.encodeWithSignature("owner()"), abi.encode(address(p.home)));
        console2.log("Verified canonical successor Hub", address(p.home));
        console2.log("Verified canonical successor Satellite", address(p.remote));
        console2.log("Permanently paused legacy receiver owner", address(p.seal));
    }
}
