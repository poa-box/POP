// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {PasskeyAccount} from "./PasskeyAccount.sol";

/// @notice Recovery-aware fallback for upgrades from this wallet baseline.
/// @dev Authorize the runtime through PoaManager and install it with a fresh registry version.
///      The manager advances the recovery epoch on every installation.
contract PasskeyAccountRecoveryFallback is PasskeyAccount {}
