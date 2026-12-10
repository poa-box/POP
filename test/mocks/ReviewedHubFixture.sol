// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";

/// @dev Construct manifests for tests that simulate many chains within one EVM.
contract ReviewedHubFixture is PoaManagerHub {
    constructor(address pm, address mailbox_) PoaManagerHub(pm, mailbox_) {}

    function fixtureUpgrade(string memory name, address target, string memory version) external payable onlyOwner {
        RemoteCommand.Action memory action;
        action.kind = 1;
        action.typeName = name;
        action.version = version;
        action.target = target;
        action.previousImplementation = poaManager.getCurrentImplementationById(keccak256(bytes(name)));
        _executeReviewed(fixtureRelease(action, msg.value));
    }

    function fixtureAdd(string memory name, address target) external payable onlyOwner {
        RemoteCommand.Action memory action;
        action.kind = 2;
        action.typeName = name;
        action.target = target;
        _executeReviewed(fixtureRelease(action, msg.value));
    }

    function fixtureAdmin(address target, bytes calldata data) external payable onlyOwner {
        RemoteCommand.Action memory action;
        action.kind = 3;
        action.target = target;
        action.data = data;
        action.returnHash = keccak256("");
        bytes memory read = abi.encodeWithSignature("value()");
        (bool ok, bytes memory value) = target.staticcall(read);
        action.beforeChecks = new RemoteCommand.StateCheck[](1);
        action.afterChecks = new RemoteCommand.StateCheck[](1);
        if (ok && data.length == 36) {
            action.beforeChecks[0] = RemoteCommand.StateCheck(target, read, keccak256(value));
            action.afterChecks[0] = RemoteCommand.StateCheck(target, read, keccak256(data[4:]));
        } else {
            read = abi.encodeWithSignature("owner()");
            action.beforeChecks[0] = RemoteCommand.StateCheck(address(this), read, keccak256(abi.encode(owner())));
            action.afterChecks[0] = action.beforeChecks[0];
        }
        _executeReviewed(fixtureRelease(action, msg.value));
    }

    function fixtureRelease(RemoteCommand.Action memory action, uint256 fees)
        public
        view
        returns (RemoteCommand.Release memory release)
    {
        action.runtimeHash = action.target.codehash;
        release.home = action;
        release.chainId = block.chainid;
        release.hub = address(this);
        release.validUntil = uint64(block.timestamp + 30 days);
        release.destinations = new RemoteCommand.Destination[](activeSatelliteCount);
        uint256 n;
        for (uint256 i; i < satellites.length; ++i) {
            SatelliteConfig memory sat = satellites[i];
            if (!sat.active) continue;
            release.destinations[n++] = RemoteCommand.Destination(
                i, sat.domain, address(uint160(uint256(sat.satellite))), fees / activeSatelliteCount, action
            );
        }
    }
}
