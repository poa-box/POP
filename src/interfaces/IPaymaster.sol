// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {PackedUserOperation} from "./PackedUserOperation.sol";

interface IPaymaster {
    enum PostOpMode {
        opSucceeded,
        opReverted,
        postOpReverted
    }

    function validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash, uint256 maxCost)
        external
        returns (bytes memory context, uint256 validationData);

    /// @dev In v0.7, EntryPoint skips the callback for postOpReverted. The supplied gas
    /// cost excludes the callback and the final unused execution gas penalty.
    function postOp(PostOpMode mode, bytes calldata context, uint256 actualGasCost, uint256 actualUserOpFeePerGas)
        external;
}
