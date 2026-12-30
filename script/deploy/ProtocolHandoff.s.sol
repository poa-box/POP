// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ProtocolCustody} from "../helpers/ProtocolCustody.sol";
import {ProtocolTimelock} from "../../src/ProtocolTimelock.sol";

/// @notice Generate custody handoff calls for a target implementing Ownable2Step (including Hub
/// and Satellite). The current owner nominates, the governor schedules, any account can finalize.
/// Read-only. Governance calldata includes the exact target, controller, predecessor and salt.
contract PrepareProtocolHandoff is Script {
    function run() public view returns (bytes memory nomination, bytes memory schedule, bytes memory execution) {
        Ownable2Step target = Ownable2Step(vm.envAddress("HANDOFF_TARGET"));
        ProtocolTimelock controller = ProtocolTimelock(payable(vm.envAddress("HANDOFF_TIMELOCK")));
        address proposer = vm.envAddress("HANDOFF_PROPOSER");
        bytes32 salt = vm.envBytes32("HANDOFF_SALT");
        require(address(target).code.length > 0 && address(controller).code.length > 0, "Wrong handoff addresses");
        ProtocolCustody.verify(
            address(controller),
            proposer,
            vm.envAddress("HANDOFF_CANCELLER"),
            vm.envUint("HANDOFF_DELAY"),
            vm.envBytes32("HANDOFF_TIMELOCK_RUNTIME_HASH")
        );
        bytes memory accept = ProtocolCustody.ownershipAcceptance(target, address(controller));
        nomination = abi.encodeCall(target.transferOwnership, (address(controller)));
        schedule = abi.encodeCall(
            controller.schedule, (address(controller), 0, accept, bytes32(0), salt, controller.getMinDelay())
        );
        execution = abi.encodeCall(controller.execute, (address(controller), 0, accept, bytes32(0), salt));
    }
}

contract VerifyProtocolHandoff is Script {
    function run() public view {
        Ownable2Step target = Ownable2Step(vm.envAddress("HANDOFF_TARGET"));
        address expected = vm.envAddress("HANDOFF_TIMELOCK");
        ProtocolCustody.verify(
            expected,
            vm.envAddress("HANDOFF_PROPOSER"),
            vm.envAddress("HANDOFF_CANCELLER"),
            vm.envUint("HANDOFF_DELAY"),
            vm.envBytes32("HANDOFF_TIMELOCK_RUNTIME_HASH")
        );
        require(target.owner() == expected && target.pendingOwner() == address(0), "Ownership handoff incomplete");
    }
}
