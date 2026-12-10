// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {IEntryPoint} from "../interfaces/IEntryPoint.sol";
import {PaymasterHubErrors} from "./PaymasterHubErrors.sol";

library PaymasterLiquidityLib {
    bytes32 private constant SLOT = keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.liquidity")) - 1));

    uint256 internal constant MIN_POST_OP_GAS = 80_000;
    uint256 internal constant MAX_POST_OP_GAS = 150_000;

    struct Ledger {
        uint256 orgClaims;
        bool initialized;
        mapping(bytes32 => mapping(bytes32 => uint256)) budgetRevision;
        mapping(bytes32 => bool) includedOrg;
    }

    error AccountingNotInitialized();
    error AccountingAlreadyInitialized();
    error OrgReconciliationRequired();
    event LiquidityInitialized(uint256 orgClaims, uint256 solidarityClaims);

    function ledger() internal pure returns (Ledger storage state) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") {
            state.slot := slot
        }
    }

    function initialize(address entryPoint, uint256 orgClaims, uint256 solidarity) internal {
        Ledger storage state = ledger();
        if (state.initialized) revert AccountingAlreadyInitialized();
        requireBacking(entryPoint, orgClaims + solidarity);
        state.orgClaims = orgClaims;
        state.initialized = true;
        emit LiquidityInitialized(orgClaims, solidarity);
    }

    function activeLedger() internal view returns (Ledger storage state) {
        state = ledger();
        if (!state.initialized) revert AccountingNotInitialized();
    }

    function orgLedger(bytes32 orgId) internal view returns (Ledger storage state) {
        state = activeLedger();
        if (!state.includedOrg[orgId]) revert OrgReconciliationRequired();
    }

    /// @dev EntryPoint removes the current prefund before validation and restores the unused
    /// portion after postOp. Use this at activation and before withdrawals, outside validation.
    function requireBacking(address entryPoint, uint256 claims) internal view {
        if (claims > IEntryPoint(entryPoint).balanceOf(address(this))) {
            revert PaymasterHubErrors.InsufficientFunds();
        }
    }
}
