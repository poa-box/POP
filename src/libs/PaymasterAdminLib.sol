// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {IEntryPoint} from "../interfaces/IEntryPoint.sol";
import {IHats} from "lib/hats-protocol/src/Interfaces/IHats.sol";
import {PaymasterLiquidityLib} from "./PaymasterLiquidityLib.sol";
import {PaymasterHubErrors} from "./PaymasterHubErrors.sol";

/// @title PaymasterAdminLib
/// @author POA Engineering
/// @notice Delegatecall library for withdrawals, legacy liquidity activation and protocol admin changes.
/// @dev External functions in a Solidity `library` are delegatecalled by the caller, so
///      `msg.sender` / `msg.value` are preserved and all storage reads/writes hit the
///      HUB's ERC-7201 namespaced slots. The slot constants and struct layouts below MUST
///      stay byte-for-byte in sync with PaymasterHub.
library PaymasterAdminLib {
    // ── ERC-7201 storage locations (must match PaymasterHub exactly) ──
    bytes32 private constant MAIN_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.main")) - 1));
    bytes32 private constant ORGS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.orgs")) - 1));
    bytes32 private constant FINANCIALS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.financials")) - 1));
    bytes32 private constant SOLIDARITY_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.solidarity")) - 1));

    // ── Storage structs (must match PaymasterHub exactly) ──
    struct MainStorage {
        address entryPoint;
        address hats;
        address poaManager;
        address orgRegistrar;
        address protocolAdmin;
    }

    struct OrgConfig {
        uint256 adminHatId;
        uint256 operatorHatId;
        bool paused;
        uint40 registeredAt;
        bool bannedFromSolidarity;
    }

    struct OrgFinancials {
        uint128 deposited;
        uint128 spent;
        uint128 solidarityUsedThisPeriod;
        uint32 periodStart;
    }

    struct SolidarityFund {
        uint128 balance;
        uint32 numActiveOrgs;
        uint16 feePercentageBps;
        bool distributionPaused;
    }

    // ── Events (re-declared so they emit from the hub's context) ──
    event OrgDepositWithdrawn(bytes32 indexed orgId, address indexed to, uint256 amount);
    event SolidarityWithdrawn(address indexed to, uint256 amount);
    event ProtocolAdminSet(address indexed previousAdmin, address indexed newAdmin);

    // ─────────────────────────────────────────────────────────────────────────
    // M-04 — Withdraw paths
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Withdraw an org's unspent deposit back out of the EntryPoint (M-04).
    /// @dev Org-admin gated. Bounded by `deposited - spent`. Reduces `deposited` and
    ///      `deposited`-tracked solidarity accounting stays consistent because withdrawing
    ///      only touches the org's own funds. Callers wrap this in `nonReentrant`; state is
    ///      updated before the EntryPoint call (checks-effects-interactions).
    /// @param orgId The organization whose deposit is being withdrawn.
    /// @param to Recipient of the withdrawn ETH (must be non-zero).
    /// @param amount Amount to withdraw; must be <= (deposited - spent).
    function withdrawOrgDeposit(bytes32 orgId, address payable to, uint256 amount) external {
        if (to == address(0)) revert PaymasterHubErrors.ZeroAddress();
        if (amount == 0) revert PaymasterHubErrors.ZeroAmount();

        OrgConfig storage org = _orgs()[orgId];
        if (org.adminHatId == 0) revert PaymasterHubErrors.OrgNotRegistered();
        if (!IHats(_main().hats).isWearerOfHat(msg.sender, org.adminHatId)) {
            revert PaymasterHubErrors.NotAdmin();
        }

        OrgFinancials storage fin = _financials()[orgId];
        uint256 available =
            uint256(fin.deposited) > uint256(fin.spent) ? uint256(fin.deposited) - uint256(fin.spent) : 0;
        if (amount > available) revert PaymasterHubErrors.InsufficientOrgBalance();

        PaymasterLiquidityLib.Ledger storage state = PaymasterLiquidityLib.orgLedger(orgId);
        PaymasterLiquidityLib.requireBacking(_main().entryPoint, state.orgClaims + _solidarity().balance);
        state.orgClaims -= amount;

        // Effect: reduce the org's tracked deposit before the external call.
        fin.deposited -= uint128(amount);

        // Interaction: pull the ETH out of the EntryPoint to the recipient.
        IEntryPoint(_main().entryPoint).withdrawTo(to, amount);

        emit OrgDepositWithdrawn(orgId, to, amount);
    }

    /// @notice Emergency/solidarity withdraw from the EntryPoint deposit (M-04).
    /// @dev PoaManager-gated. Bounded by the solidarity fund balance so it can never pull
    ///      out ETH that belongs to an org's tracked deposit. Intended for fund migration
    ///      or emergency rescue; a future governance upgrade can re-gate this.
    /// @param to Recipient of the withdrawn ETH (must be non-zero).
    /// @param amount Amount to withdraw; must be <= solidarity.balance.
    function withdrawSolidarity(address payable to, uint256 amount) external {
        if (to == address(0)) revert PaymasterHubErrors.ZeroAddress();
        if (amount == 0) revert PaymasterHubErrors.ZeroAmount();
        if (msg.sender != _main().poaManager) revert PaymasterHubErrors.NotPoaManager();

        SolidarityFund storage sol = _solidarity();
        if (amount > uint256(sol.balance)) revert PaymasterHubErrors.InsufficientFunds();

        uint256 orgClaims = PaymasterLiquidityLib.activeLedger().orgClaims;
        PaymasterLiquidityLib.requireBacking(_main().entryPoint, orgClaims + sol.balance);

        // Effect before interaction.
        sol.balance -= uint128(amount);

        IEntryPoint(_main().entryPoint).withdrawTo(to, amount);

        emit SolidarityWithdrawn(to, amount);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // M-10 — protocolAdmin setter (replaces unauthenticated reinitializeProtocolAdmin)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Set the protocol-level admin, gated to the PoaManager (M-10).
    /// @dev Replaces the unauthenticated `reinitializeProtocolAdmin(address)` reinitializer,
    ///      which any address could front-run once a new impl was live but unconsumed. This
    ///      is an ordinary poaManager-gated setter with no reinitializer, so it can be
    ///      re-run and cannot be seized.
    /// @param newAdmin The new protocolAdmin (may be zero to disable the protocol-admin path).
    function setProtocolAdmin(address newAdmin) external {
        MainStorage storage m = _main();
        if (msg.sender != m.poaManager) revert PaymasterHubErrors.NotPoaManager();
        address prev = m.protocolAdmin;
        m.protocolAdmin = newAdmin;
        emit ProtocolAdminSet(prev, newAdmin);
    }

    error InvalidReconciliation();
    event LegacyLiquidityReconciled(bytes32 indexed reconciliation);

    function initializeLiquidity(bytes32[] calldata orgIds, bytes32 reconciliation) external {
        MainStorage storage main = _main();
        if (msg.sender != main.poaManager) revert PaymasterHubErrors.NotPoaManager();
        uint256 solidarity = _solidarity().balance;
        bytes32 digest = keccak256(abi.encode(block.chainid, address(this), main.entryPoint, solidarity));
        uint256 orgClaims;
        for (uint256 i; i < orgIds.length; ++i) {
            bytes32 orgId = orgIds[i];
            if ((i != 0 && orgId <= orgIds[i - 1]) || _orgs()[orgId].adminHatId == 0) {
                revert InvalidReconciliation();
            }
            OrgFinancials storage org = _financials()[orgId];
            uint256 deposited = org.deposited;
            uint256 spent = org.spent;
            if (deposited > spent) orgClaims += deposited - spent;
            PaymasterLiquidityLib.ledger().includedOrg[orgId] = true;
            digest = keccak256(abi.encode(digest, orgId, deposited, spent));
        }
        if (digest != reconciliation) revert InvalidReconciliation();
        PaymasterLiquidityLib.initialize(main.entryPoint, orgClaims, solidarity);
        emit LegacyLiquidityReconciled(digest);
    }

    event LegacyOrgIncluded(bytes32 indexed orgId, uint256 openingClaim);

    function reconcileLegacyOrg(bytes32 orgId) external {
        PaymasterLiquidityLib.Ledger storage state = PaymasterLiquidityLib.activeLedger();
        if (state.includedOrg[orgId]) return;
        if (_orgs()[orgId].adminHatId == 0) revert PaymasterHubErrors.OrgNotRegistered();
        OrgFinancials storage org = _financials()[orgId];
        uint256 claim = org.deposited > org.spent ? org.deposited - org.spent : 0;
        uint256 total = state.orgClaims + claim;
        PaymasterLiquidityLib.requireBacking(_main().entryPoint, total + _solidarity().balance);
        state.orgClaims = total;
        state.includedOrg[orgId] = true;
        emit LegacyOrgIncluded(orgId, claim);
    }

    // ── Storage accessors (mirror PaymasterHub's private getters) ──
    function _main() private pure returns (MainStorage storage $) {
        bytes32 slot = MAIN_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _orgs() private pure returns (mapping(bytes32 => OrgConfig) storage $) {
        bytes32 slot = ORGS_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _financials() private pure returns (mapping(bytes32 => OrgFinancials) storage $) {
        bytes32 slot = FINANCIALS_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _solidarity() private pure returns (SolidarityFund storage $) {
        bytes32 slot = SOLIDARITY_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }
}
