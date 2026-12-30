// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";

/// @dev The installed Forge returns eth_getTransactionByHash as an ABI tuple, with JSON keys sorted
/// alphabetically. Scalar hex quantities are dynamic bytes, addresses and hashes are static words.
/// Validate field positions with the canonical log's block/transaction hashes, height and tx index.
library GnosisRecoveryTransaction {
    error UnknownTransactionSchema(bytes32 transactionHash);

    function matches(Vm vm, Vm.EthGetLogs memory entry, address proposer, address governor, bytes32 inputHash)
        internal
        returns (bool)
    {
        bytes memory txFields =
            vm.rpc("eth_getTransactionByHash", string.concat('["', vm.toString(entry.transactionHash), '"]'));
        if (_word(txFields, 0) != bytes32(uint256(32))) revert UnknownTransactionSchema(entry.transactionHash);
        // accessList, authorizationList and blobVersionedHashes, when present, sort before blockHash.
        uint256 blockField = 1;
        while (blockField <= 4 && _word(txFields, blockField) != entry.blockHash) ++blockField;
        // Anvil and some newer clients include blockTimestamp between blockNumber and chainId.
        uint256 hashField = blockField + 6;
        if (_word(txFields, hashField) != entry.transactionHash) ++hashField;
        // blockHash, blockNumber, chainId, from, gas, gasPrice, hash, input
        if (
            blockField > 4 || _word(txFields, hashField) != entry.transactionHash
                || _quantity(txFields, blockField + 1) != entry.blockNumber || _quantity(txFields, hashField - 4) != 100
        ) revert UnknownTransactionSchema(entry.transactionHash);
        uint256 from = uint256(_word(txFields, hashField - 3));
        if (from == 0 || from > type(uint160).max) revert UnknownTransactionSchema(entry.transactionHash);
        (uint256 dataOffset, uint256 dataLength) = _dynamic(txFields, hashField + 1);
        if (dataOffset == 0) revert UnknownTransactionSchema(entry.transactionHash);
        bytes32 actualHash;
        assembly ("memory-safe") { actualHash := keccak256(add(add(txFields, 32), dataOffset), dataLength) }
        if (address(uint160(from)) != proposer || actualHash != inputHash) return false;

        // After input: [optional fee fields], nonce, r, s, to, transactionIndex, type, v, value.
        // Type 0/1 has no fee fields, type 2/4 has two, type 3 has three.
        for (uint256 extra; extra <= 3; ++extra) {
            if (extra == 1) continue;
            uint256 targetField = hashField + 5 + extra;
            uint256 txType = _quantity(txFields, targetField + 2);
            bool recognized = (extra == 0 && txType <= 1) || (extra == 2 && (txType == 2 || txType == 4))
                || (extra == 3 && txType == 3);
            if (!recognized || _quantity(txFields, targetField + 1) != entry.transactionIndex) continue;
            uint256 target = uint256(_word(txFields, targetField));
            uint256 value = _quantity(txFields, targetField + 4);
            if (target > type(uint160).max || value == type(uint256).max) {
                revert UnknownTransactionSchema(entry.transactionHash);
            }
            return address(uint160(target)) == governor && value == 0;
        }
        revert UnknownTransactionSchema(entry.transactionHash);
    }

    function _word(bytes memory fields, uint256 index) private pure returns (bytes32 result) {
        if (index >= fields.length / 32) return bytes32(0);
        assembly ("memory-safe") { result := mload(add(add(fields, 32), mul(index, 32))) }
    }

    function _dynamic(bytes memory fields, uint256 index) private pure returns (uint256 start, uint256 length) {
        // Object fields use offsets relative to the tuple start (word 1).
        uint256 offset = uint256(_word(fields, index));
        if (fields.length < 64 || offset < index * 32 || offset > fields.length - 64 || offset % 32 != 0) {
            return (0, 0);
        }
        length = uint256(_word(fields, offset / 32 + 1));
        start = offset + 64;
        if (length > fields.length - start) return (0, 0);
    }

    function _quantity(bytes memory fields, uint256 index) private pure returns (uint256) {
        (uint256 start, uint256 length) = _dynamic(fields, index);
        if (start == 0 || length == 0 || length > 32) return type(uint256).max;
        return uint256(_word(fields, start / 32)) >> (256 - 8 * length);
    }
}
