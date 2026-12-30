// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {PaymasterHubErrors} from "./PaymasterHubErrors.sol";
import {PaymasterGraceLib} from "./PaymasterGraceLib.sol";
import {PaymasterLiquidityLib} from "./PaymasterLiquidityLib.sol";

/// @notice Prefund debits and bounded postOp rebates for PaymasterHub.
library PaymasterFinanceLib {
    // ── ERC-7201 storage locations (must match PaymasterHub exactly) ──
    bytes32 private constant ORGS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.orgs")) - 1));
    bytes32 private constant BUDGETS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.budgets")) - 1));
    bytes32 private constant FINANCIALS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.financials")) - 1));
    bytes32 private constant SOLIDARITY_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.solidarity")) - 1));
    bytes32 private constant GRACEPERIOD_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.graceperiod")) - 1));

    // ── Storage structs (must match PaymasterHub exactly) ──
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

    struct GracePeriodConfig {
        uint32 initialGraceDays;
        uint128 maxSpendDuringGrace;
        uint128 minDepositRequired;
    }

    struct Budget {
        uint128 capPerEpoch;
        uint128 usedInEpoch;
        uint32 epochLen;
        uint32 epochStart;
    }

    // ── Events (re-declared so they emit from the hub's context; must match PaymasterHubErrors) ──
    event UsageIncreased(
        bytes32 indexed orgId, bytes32 subjectKey, uint256 delta, uint128 usedInEpoch, uint32 epochStart
    );
    event SolidarityFeeCollected(bytes32 indexed orgId, uint256 amount);
    event OrgSpendingRecorded(
        bytes32 indexed orgId, uint256 fromDeposits, uint256 fromSolidarity, uint256 solidarityFee
    );

    function currentPeriod(uint256 periodStart, uint256 registeredAt, uint128 used)
        internal
        view
        returns (uint32 start, uint128 currentUsage)
    {
        uint256 anchor = periodStart == 0 ? registeredAt : periodStart;
        if (block.timestamp >= anchor + 90 days) {
            return (uint32(anchor + ((block.timestamp - anchor) / 90 days) * 90 days), 0);
        }
        return (uint32(anchor), used);
    }

    function rollPeriod(OrgFinancials storage org, uint256 registeredAt) private {
        (org.periodStart, org.solidarityUsedThisPeriod) =
            currentPeriod(org.periodStart, registeredAt, org.solidarityUsedThisPeriod);
    }

    function depositForOrg(bytes32 orgId, uint256 amount) external {
        OrgFinancials storage org = _financials()[orgId];
        if (amount > type(uint128).max) revert PaymasterHubErrors.Overflow();
        if (org.deposited == 0) {
            _solidarity().numActiveOrgs++;
        }
        rollPeriod(org, _orgs()[orgId].registeredAt);
        // A historical spent deficit can consume part of the top-up without creating a claim.
        uint256 beforeDeposit = _available(org);
        org.deposited += uint128(amount);
        PaymasterLiquidityLib.orgLedger(orgId).orgClaims += _available(org) - beforeDeposit;
    }

    function previewOrgFunding(bytes32 orgId, uint256 maxCost) external view returns (bytes4 failure) {
        (failure,,) = _quoteOrgFunding(orgId, maxCost);
    }

    function _quoteOrgFunding(bytes32 orgId, uint256 maxCost)
        private
        view
        returns (bytes4 failure, uint256 fromFund, bool feeExempt)
    {
        if (!PaymasterLiquidityLib.ledger().includedOrg[orgId]) {
            return (PaymasterLiquidityLib.OrgReconciliationRequired.selector, 0, false);
        }
        OrgFinancials storage org = _financials()[orgId];
        SolidarityFund storage fund = _solidarity();
        uint256 available = _available(org);
        if (fund.distributionPaused) {
            if (maxCost > available) return (PaymasterHubErrors.InsufficientOrgBalance.selector, 0, false);
            return (bytes4(0), 0, false);
        }

        OrgConfig storage config = _orgs()[orgId];
        GracePeriodConfig storage grace = _grace();
        if (config.bannedFromSolidarity) return (PaymasterHubErrors.OrgIsBanned.selector, 0, false);
        feeExempt = available < grace.minDepositRequired
            && PaymasterGraceLib.isInGracePeriod(config.registeredAt, grace.initialGraceDays);
        if (!feeExempt && available < grace.minDepositRequired) {
            return (PaymasterHubErrors.InsufficientDepositForSolidarity.selector, 0, false);
        }
        uint256 allowance = feeExempt
            ? grace.maxSpendDuringGrace
            : PaymasterGraceLib.calculateMatchAllowance(available, grace.minDepositRequired);
        (, uint128 used) = currentPeriod(org.periodStart, config.registeredAt, org.solidarityUsedThisPeriod);
        uint256 required = feeExempt ? maxCost : maxCost - _min(maxCost, available);
        uint256 remaining = allowance - _min(allowance, used);
        remaining = _min(remaining, type(uint128).max - used);
        if (required > remaining) {
            failure = feeExempt
                ? PaymasterHubErrors.GracePeriodSpendLimitReached.selector
                : PaymasterHubErrors.SolidarityLimitExceeded.selector;
            return (failure, 0, feeExempt);
        }
        if (required > fund.balance) return (PaymasterHubErrors.InsufficientFunds.selector, 0, feeExempt);
        uint256 preferred = feeExempt ? maxCost : maxCost / 2;
        fromFund = _min(_min(remaining, fund.balance), preferred > required ? preferred : required);
    }

    function prechargeOrg(bytes32 orgId, uint256 maxCost)
        external
        returns (uint256 fromOrg, uint256 fromFund, bool feeExempt, uint16 feeBps)
    {
        bytes4 failure;
        (failure, fromFund, feeExempt) = _quoteOrgFunding(orgId, maxCost);
        if (failure != bytes4(0)) {
            assembly ("memory-safe") {
                mstore(0, failure)
                revert(0, 4)
            }
        }
        OrgFinancials storage org = _financials()[orgId];
        SolidarityFund storage fund = _solidarity();
        rollPeriod(org, _orgs()[orgId].registeredAt);
        fund.balance -= uint128(fromFund);
        org.solidarityUsedThisPeriod += uint128(fromFund);
        fromOrg = maxCost - fromFund;
        org.spent += uint128(fromOrg);
        PaymasterLiquidityLib.activeLedger().orgClaims -= fromOrg;
        feeBps = feeExempt ? 0 : fund.feePercentageBps;
    }

    /// @dev The validation charge remains if v0.7 rolls back or skips postOp. On a completed
    /// callback, conservatively include the entire callback gas limit, EntryPoint call
    /// overhead and the maximum v0.7 unused execution gas penalty before issuing a rebate.
    function billableCost(uint256 prefund, uint256 cost, uint256 gasPrice, uint256 overheadGas)
        internal
        pure
        returns (uint256)
    {
        if (cost >= prefund || (gasPrice != 0 && overheadGas > (prefund - cost) / gasPrice)) return prefund;
        return cost + overheadGas * gasPrice;
    }

    function settleOrg(
        bytes32 orgId,
        bytes32 subjectKey,
        uint32 epochStart,
        uint256 cost,
        uint256 fromOrg,
        uint256 fromFund,
        bool feeExempt,
        uint16 feeBps,
        uint256 budgetRevision
    ) external {
        uint256 prefund = fromOrg + fromFund;
        Budget storage budget = _budgets()[orgId][subjectKey];
        PaymasterLiquidityLib.Ledger storage state = PaymasterLiquidityLib.ledger();
        if (
            budget.epochStart == epochStart && budget.usedInEpoch >= prefund
                && state.budgetRevision[orgId][subjectKey] == budgetRevision
        ) {
            budget.usedInEpoch -= uint128(prefund - cost);
            emit UsageIncreased(orgId, subjectKey, cost, budget.usedInEpoch, epochStart);
        }

        // Use only this operation's precharged allocation. Configuration and other
        // operations' deposits and reservations can change before this callback.
        uint256 fundCost = _min(fromFund, feeExempt ? cost : cost / 2);
        if (cost - fundCost > fromOrg) fundCost = cost - fromOrg;
        uint256 orgCost = cost - fundCost;
        uint256 orgRebate = fromOrg - orgCost;
        uint256 fundRebate = fromFund - fundCost;
        OrgFinancials storage org = _financials()[orgId];
        SolidarityFund storage fund = _solidarity();
        org.spent -= uint128(orgRebate);
        org.solidarityUsedThisPeriod -= uint128(fundRebate);
        // A donation during execution can fill the fund's representation before the rebate.
        fund.balance += uint128(_min(fundRebate, type(uint128).max - fund.balance));

        uint256 fee;
        if (feeBps != 0) {
            fee = _min(_available(org), cost * feeBps / 10_000);
            fee = _min(fee, type(uint128).max - fund.balance);
            org.spent += uint128(fee);
            fund.balance += uint128(fee);
            if (fee != 0) emit SolidarityFeeCollected(orgId, fee);
        }
        state.orgClaims = state.orgClaims + orgRebate - fee;
        emit OrgSpendingRecorded(orgId, orgCost, fundCost, fee);
    }

    function _available(OrgFinancials storage org) private view returns (uint256) {
        return org.deposited > org.spent ? org.deposited - org.spent : 0;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    // ── Storage accessors ──
    function _orgs() private pure returns (mapping(bytes32 => OrgConfig) storage $) {
        bytes32 slot = ORGS_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _budgets() private pure returns (mapping(bytes32 => mapping(bytes32 => Budget)) storage $) {
        bytes32 slot = BUDGETS_STORAGE_LOCATION;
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

    function _grace() private pure returns (GracePeriodConfig storage $) {
        bytes32 slot = GRACEPERIOD_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }
}
