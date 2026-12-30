// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";

/// @notice Read-only verification of an upgrade manifest on the chain selected by --rpc-url.
/// @dev The storage-layout CI job compares compiler outputs. This check binds that review to the
/// deployed predecessor and candidate bytecode, including any linked library addresses.
contract ValidateUpgrade is Script {
    error WrongChain();
    error UnexpectedImplementation();
    error UnexpectedRuntime(address target);

    function run() external view {
        if (block.chainid != vm.envUint("UPGRADE_CHAIN_ID")) revert WrongChain();
        address beacon = vm.envAddress("UPGRADE_BEACON");
        address prior = vm.envAddress("UPGRADE_PREDECESSOR");
        if (IBeacon(beacon).implementation() != prior) revert UnexpectedImplementation();
        _checkRuntime(prior, vm.envBytes32("UPGRADE_PREDECESSOR_HASH"));
        address next = vm.envAddress("UPGRADE_CANDIDATE");
        if (next == prior) revert UnexpectedImplementation();
        _checkRuntime(next, vm.envBytes32("UPGRADE_CANDIDATE_HASH"));
    }

    function _checkRuntime(address target, bytes32 expected) private view {
        if (target.code.length == 0 || target.codehash != expected) revert UnexpectedRuntime(target);
    }
}
