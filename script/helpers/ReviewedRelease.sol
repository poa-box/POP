// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ProtocolCustody} from "./ProtocolCustody.sol";
import {ProtocolTimelock} from "../../src/ProtocolTimelock.sol";
import {Vm} from "forge-std/Vm.sol";
import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";

/// @dev Upgrade scripts deliberately require an independently reviewed ABI-encoded Release.
/// The key includes the local operation so multi-step ceremonies cannot reuse the wrong manifest.
/// No RPC observation is substituted for a missing expected code hash, predecessor, or state.
library ReviewedRelease {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function manifest(
        PoaManagerHub hub,
        uint8 kind,
        string memory name,
        address target,
        string memory version,
        bytes memory data
    ) internal view returns (RemoteCommand.Release memory release) {
        bytes32 key = keccak256(abi.encode(block.chainid, address(hub), kind, name, target, version, data));
        release = abi.decode(VM.envBytes(string.concat("REVIEWED_RELEASE_", VM.toString(key))), (RemoteCommand.Release));
        require(
            release.hub == address(hub) && release.chainId == block.chainid && release.validUntil > block.timestamp,
            "Release header mismatch"
        );
        require(
            release.home.kind == kind && release.home.target == target
                && keccak256(bytes(name)) == keccak256(bytes(release.home.typeName))
                && keccak256(bytes(version)) == keccak256(bytes(release.home.version))
                && keccak256(data) == keccak256(release.home.data),
            "Release action mismatch"
        );
    }

    error PendingTargetOperation(address controller, bytes scheduleCalldata, bytes executeCalldata);

    function wrapped(PoaManagerHub hub, bytes memory payload) internal view returns (bytes memory) {
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(hub);
        action.runtimeHash = address(hub).codehash;
        action.data = payload;
        action.returnHash = keccak256("");
        action.beforeChecks =
            ProtocolCustody.check(address(hub), abi.encodeCall(hub.owner, ()), keccak256(abi.encode(hub.owner())));
        action.afterChecks = action.beforeChecks;
        return abi.encodeCall(ProtocolTimelock.callChecked, (action));
    }

    function preparation(PoaManagerHub hub, bytes memory payload, uint64 validUntil, uint256 value)
        internal
        view
        returns (address controller, bytes memory scheduleCall, bytes memory executeCall)
    {
        controller = hub.owner();
        ProtocolTimelock timelock = ProtocolTimelock(payable(controller));
        uint256 delay = timelock.getMinDelay();
        uint256 expectedGovernanceExecution = VM.envUint("EXPECTED_GOVERNANCE_EXECUTION_AT");
        require(
            expectedGovernanceExecution >= block.timestamp && delay >= 2 days
                && validUntil >= expectedGovernanceExecution + delay + RemoteCommand.DELIVERY_MARGIN,
            "Release deadline too early"
        );
        bytes memory callData = wrapped(hub, payload);
        bytes32 salt = VM.envBytes32("RELEASE_SALT");
        scheduleCall = abi.encodeCall(timelock.schedule, (controller, value, callData, bytes32(0), salt, delay));
        executeCall = abi.encodeCall(timelock.execute, (controller, value, callData, bytes32(0), salt));
    }

    function totalFee(RemoteCommand.Release memory release) internal pure returns (uint256 fee) {
        for (uint256 i; i < release.destinations.length; ++i) {
            fee += release.destinations[i].fee;
        }
    }

    function _submit(PoaManagerHub hub, RemoteCommand.Release memory release) private {
        uint256 fee = totalFee(release);
        address owner = hub.owner();
        if (owner.code.length == 0) {
            // Bootstrap owner; the signed complete release remains mandatory.
            hub.executeReviewed{value: fee}(release);
            return;
        }
        ProtocolTimelock controller = ProtocolTimelock(payable(owner));
        bytes memory checked = wrapped(hub, abi.encodeCall(hub.executeReviewed, (release)));
        bytes32 salt = VM.envBytes32("RELEASE_SALT");
        if (!controller.isOperationReady(controller.hashOperation(owner, fee, checked, bytes32(0), salt))) {
            revert PendingTargetOperation(
                owner,
                abi.encodeCall(controller.schedule, (owner, fee, checked, bytes32(0), salt, controller.getMinDelay())),
                abi.encodeCall(controller.execute, (owner, fee, checked, bytes32(0), salt))
            );
        }
        controller.execute{value: fee}(owner, fee, checked, bytes32(0), salt);
    }

    function upgrade(PoaManagerHub hub, string memory name, address impl, string memory version) internal {
        _submit(hub, manifest(hub, 1, name, impl, version, ""));
    }

    function add(PoaManagerHub hub, string memory name, address impl) internal {
        _submit(hub, manifest(hub, 2, name, impl, "", ""));
    }

    function admin(PoaManagerHub hub, address target, bytes memory data) internal {
        _submit(hub, manifest(hub, 3, "", target, "", data));
    }
}
