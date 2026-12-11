// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {CREATE3} from "solady/utils/CREATE3.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {PoaManagerSatellite} from "../../src/crosschain/PoaManagerSatellite.sol";

library LegacyGnosisSealAddress {
    function salt(address successor) internal pure returns (bytes32) {
        return keccak256(abi.encode("Poa legacy Gnosis receiver retirement v1", successor));
    }

    function predict(address successor) internal pure returns (address) {
        return CREATE3.predictDeterministicAddress(salt(successor), 0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);
    }
}

/// @notice Permanently holds ownership of the paused, disconnected legacy Gnosis receiver.
/// @dev The incumbent nominates the CREATE3 address tied to the reviewed successor.
/// The seal can only accept ownership of this one receiver. It has no forwarding or upgrade path.
contract LegacyGnosisReceiverSeal {
    PoaManagerSatellite private constant LEGACY = PoaManagerSatellite(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
    PoaManager private constant MANAGER = PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b);

    error ReceiverNotReady();
    error WrongSuccessor();

    function seal() external {
        if (
            block.chainid != 100 || LEGACY.poaManager() != MANAGER || !LEGACY.paused()
                || LEGACY.pendingOwner() != address(this)
        ) revert ReceiverNotReady();

        PoaManagerSatellite successor = PoaManagerSatellite(MANAGER.owner());
        if (
            address(successor) == address(LEGACY) || address(successor).code.length == 0
                || LegacyGnosisSealAddress.predict(address(successor)) != address(this)
                || successor.poaManager() != MANAGER || successor.mailbox() != LEGACY.mailbox()
                || successor.hubDomain() != 42161 || successor.hubAddress() == bytes32(0)
                || successor.hubAddress() == LEGACY.hubAddress() || successor.paused()
        ) revert WrongSuccessor();

        LEGACY.acceptOwnership();
    }
}
