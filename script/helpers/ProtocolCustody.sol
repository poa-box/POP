// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {PoaManagerHub} from "../../src/crosschain/PoaManagerHub.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ProtocolTimelock, POA_ARBITRUM_EXECUTOR} from "../../src/ProtocolTimelock.sol";
import {RemoteCommand} from "../../src/crosschain/RemoteCommand.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

library ProtocolCustody {
    function manages(PoaManagerHub hub, PoaManager manager) internal view returns (bool) {
        return address(hub.poaManager()) == address(manager) && manager.owner() == address(hub);
    }

    function verify(address account, address proposer, address guardian, uint256 delay, bytes32 expectedHash)
        internal
        view
    {
        require(proposer != guardian, "Wrong timelock policy");
        _verify(account, proposer, guardian, delay, expectedHash);
    }

    function verifyArbitrumHub(address account, uint256 delay, bytes32 expectedHash) internal view {
        require(block.chainid == 42161 && POA_ARBITRUM_EXECUTOR.code.length != 0, "Arbitrum Poa Executor required");
        _verify(account, POA_ARBITRUM_EXECUTOR, POA_ARBITRUM_EXECUTOR, delay, expectedHash);
    }

    function _verify(address account, address proposer, address guardian, uint256 delay, bytes32 expectedHash)
        private
        view
    {
        require(account.code.length != 0 && account.codehash == expectedHash, "Unreviewed timelock");
        ProtocolTimelock t = ProtocolTimelock(payable(account));
        require(
            proposer != address(0) && guardian != address(0) && delay >= 2 days && t.getMinDelay() == delay,
            "Wrong timelock policy"
        );
        require(t.governanceProposer() == proposer && t.governanceGuardian() == guardian, "Wrong immutable owners");
        // This runtime gates each privilege to the immutable identities, one open execution role,
        // the specified cancellers and a single self-admin. These memberships determine the complete set.
        require(
            t.hasRole(t.DEFAULT_ADMIN_ROLE(), account) && t.hasRole(t.PROPOSER_ROLE(), proposer)
                && t.hasRole(t.EXECUTOR_ROLE(), address(0)) && t.hasRole(t.CANCELLER_ROLE(), guardian)
                && t.hasRole(t.CANCELLER_ROLE(), proposer),
            "Wrong timelock roles"
        );
    }

    function check(address target, bytes memory data, bytes32 expected)
        internal
        pure
        returns (RemoteCommand.StateCheck[] memory list)
    {
        list = new RemoteCommand.StateCheck[](1);
        list[0] = RemoteCommand.StateCheck(target, data, expected);
    }

    function ownershipAcceptance(Ownable2Step target, address controller) internal view returns (bytes memory) {
        ProtocolTimelock.CheckedCall memory action;
        action.target = address(target);
        action.runtimeHash = address(target).codehash;
        action.data = abi.encodeCall(target.acceptOwnership, ());
        action.returnHash = keccak256("");
        action.beforeChecks =
            check(address(target), abi.encodeCall(target.pendingOwner, ()), keccak256(abi.encode(controller)));
        action.afterChecks = new RemoteCommand.StateCheck[](2);
        action.afterChecks[0] = RemoteCommand.StateCheck(
            address(target), abi.encodeCall(target.owner, ()), keccak256(abi.encode(controller))
        );
        action.afterChecks[1] = RemoteCommand.StateCheck(
            address(target), abi.encodeCall(target.pendingOwner, ()), keccak256(abi.encode(address(0)))
        );
        return abi.encodeCall(ProtocolTimelock.callChecked, (action));
    }
}
