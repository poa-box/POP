// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {VmSafe} from "forge-std/Vm.sol";

library ReleaseSigner {
    error UnexpectedReleaseSigner(address expectedSigner, address actualSigner);

    /// @dev Only an explicit broadcast may read a local signing key.
    function startBroadcast(VmSafe vm, address expectedSigner) internal {
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            string memory variableName = vm.envExists("PRIVATE_KEY") ? "PRIVATE_KEY" : "DEPLOYER_PRIVATE_KEY";
            if (vm.envExists(variableName)) {
                uint256 key = vm.envUint(variableName);
                address actualSigner = vm.addr(key);
                if (actualSigner != expectedSigner) revert UnexpectedReleaseSigner(expectedSigner, actualSigner);
                vm.startBroadcast(key);
                return;
            }
        }
        vm.startBroadcast(expectedSigner);
    }
}
