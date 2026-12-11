// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Wire format for the second generation of Hub/Satellite contracts. Previous receivers
/// must be retired before this pair is registered. Domain ids are Hyperlane domains.
library RemoteCommand {
    uint256 internal constant DELIVERY_MARGIN = 1 days;
    uint8 internal constant SKIP_EXPIRED = 0x83;
    uint8 internal constant VERSION = 0x82;

    struct Dependency {
        address target;
        bytes32 runtimeHash;
    }

    struct StateCheck {
        address target;
        bytes data;
        bytes32 returnHash;
    }

    struct Action {
        uint8 kind; // 1 = upgrade, 2 = add type, 3 = admin call
        string typeName;
        string version;
        address target;
        bytes32 runtimeHash;
        address previousImplementation;
        bytes data;
        bytes32 returnHash; // required for admin calls, including keccak256("") for void calls
        StateCheck[] beforeChecks;
        StateCheck[] afterChecks;
        Dependency[] dependencies; // addresses embedded in runtime, including linked libraries
    }

    struct Destination {
        uint256 index;
        uint32 domain;
        address recipient;
        uint256 fee;
        Action action;
    }

    struct Release {
        uint256 chainId;
        address hub;
        uint64 validUntil;
        Action home;
        Destination[] destinations;
    }

    struct Envelope {
        uint32 destination;
        address recipient;
        uint64 sequence;
        uint64 validUntil;
        Action action;
    }

    error RuntimeHashMismatch(address target);
    error UnexpectedResult();

    function checkCode(address target, bytes32 expected) internal view {
        if (target.code.length == 0 || target.codehash != expected) revert RuntimeHashMismatch(target);
    }

    function checkReturn(bytes memory result, bytes32 expected) internal pure {
        if (keccak256(result) != expected || (result.length == 32 && abi.decode(result, (bytes32)) == bytes32(0))) {
            revert UnexpectedResult();
        }
    }

    // Full response hashes are supported up to 16 KiB. Larger state should be exposed as a digest.
    uint256 internal constant MAX_RESULT_BYTES = 16_384;
    error ResponseTooLarge();

    function _copyResult() private pure returns (bytes memory result) {
        uint256 size;
        assembly ("memory-safe") { size := returndatasize() }
        if (size > MAX_RESULT_BYTES) revert ResponseTooLarge();
        result = new bytes(size);
        assembly ("memory-safe") { returndatacopy(add(result, 32), 0, size) }
    }

    function callBounded(address target, uint256 value, bytes memory data) internal returns (bytes memory result) {
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), target, value, add(data, 32), mload(data), 0, 0)
        }
        result = _copyResult();
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
    }

    function checkState(StateCheck[] memory checks) internal view {
        for (uint256 i; i < checks.length; ++i) {
            StateCheck memory check = checks[i];
            address target = check.target;
            bytes memory data = check.data;
            bool ok;
            assembly ("memory-safe") {
                ok := staticcall(gas(), target, add(data, 32), mload(data), 0, 0)
            }
            if (!ok || target.code.length == 0 || keccak256(_copyResult()) != check.returnHash) {
                revert UnexpectedResult();
            }
        }
    }

    function stream(Action memory action) internal pure returns (bytes32) {
        if (action.kind == 3) return keccak256(abi.encode(action.kind, action.target));
        return keccak256(bytes(action.typeName));
    }
}
