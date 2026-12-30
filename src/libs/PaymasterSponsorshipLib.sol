// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {PackedUserOperation} from "../interfaces/PackedUserOperation.sol";
import {PaymasterHubErrors} from "./PaymasterHubErrors.sol";
import {PaymasterCalldataLib} from "./PaymasterCalldataLib.sol";

/**
 * @title PaymasterSponsorshipLib
 * @author POA Engineering
 * @notice The solidarity-funded sponsorship flows (POA onboarding + free org deploy): validation-time
 *         eligibility/rate-limit checks and postOp usage settlement. Extracted from PaymasterHub as an
 *         EXTERNAL (delegatecall) library purely to reclaim EIP-170 bytecode headroom — the hub was at
 *         the 24,576-byte ceiling. Mirrors the HybridVoting core/config/proposals pattern.
 *
 * @dev STORAGE: operates on the HUB's own ERC-7201 namespaced slots via delegatecall — the struct
 *      definitions and slot derivations below MUST stay byte-identical to PaymasterHub's. Never
 *      reorder/remove fields (append-only, same rule as the hub). Events emitted here surface with the
 *      hub as `address` (delegatecall), so subgraph indexing is unchanged.
 */
library PaymasterSponsorshipLib {
    // ============ Constants (mirror PaymasterHub) ============
    uint8 private constant SUBJECT_TYPE_POA_ONBOARDING = 0x03;
    uint8 private constant SUBJECT_TYPE_ORG_DEPLOY = 0x04;

    // ============ Storage structs (byte-identical mirrors of PaymasterHub's) ============
    struct OnboardingConfig {
        uint128 maxGasPerCreation;
        uint128 dailyCreationLimit;
        uint128 attemptsToday;
        uint32 currentDay;
        bool enabled;
        address accountRegistry;
        uint8 maxOnboardingsPerAccount; // appended field — packs with accountRegistry
    }

    struct OrgDeployConfig {
        uint128 maxGasPerDeploy;
        uint128 dailyDeployLimit;
        uint128 attemptsToday;
        uint32 currentDay;
        uint8 maxDeploysPerAccount;
        bool enabled;
        address orgDeployer;
    }

    struct SolidarityFund {
        uint128 balance;
        uint32 numActiveOrgs;
        uint16 feePercentageBps;
        bool distributionPaused;
    }

    // Storage locations shared with PaymasterHub.
    bytes32 private constant SOLIDARITY_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.solidarity")) - 1));
    bytes32 private constant ONBOARDING_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.onboarding")) - 1));
    bytes32 private constant ORG_DEPLOY_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.orgdeploy")) - 1));
    bytes32 private constant ORG_DEPLOY_COUNTS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.orgdeploy.counts")) - 1));
    bytes32 private constant ONBOARDING_COUNTS_STORAGE_LOCATION =
        keccak256(abi.encode(uint256(keccak256("poa.paymasterhub.onboarding.counts")) - 1));

    function _getSolidarityStorage() private pure returns (SolidarityFund storage $) {
        bytes32 slot = SOLIDARITY_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _getOnboardingStorage() private pure returns (OnboardingConfig storage $) {
        bytes32 slot = ONBOARDING_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _getOrgDeployStorage() private pure returns (OrgDeployConfig storage $) {
        bytes32 slot = ORG_DEPLOY_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _getOrgDeployCountsStorage() private pure returns (mapping(address => uint8) storage $) {
        bytes32 slot = ORG_DEPLOY_COUNTS_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    function _getOnboardingCountsStorage() private pure returns (mapping(address => uint8) storage $) {
        bytes32 slot = ONBOARDING_COUNTS_STORAGE_LOCATION;
        assembly {
            $.slot := slot
        }
    }

    // ============ Validation (moved verbatim from PaymasterHub) ============

    /// @notice Validate POA onboarding eligibility (solidarity-funded account creation / profile update).
    function validateOnboardingEligibility(PackedUserOperation calldata userOp, uint256 maxCost)
        external
        returns (bytes32 subjectKey)
    {
        address account = userOp.sender;
        OnboardingConfig storage onboarding = _getOnboardingStorage();

        // Check onboarding is enabled
        if (!onboarding.enabled) revert PaymasterHubErrors.OnboardingDisabled();

        // Validate callData targets the account registry with an allowed function.
        // Allowed: registerAccount (account creation) or setProfileMetadata (profile update).
        bytes4 innerSelector;
        if (userOp.callData.length != 0) {
            innerSelector = _validateOnboardingCallData(userOp.callData, onboarding.accountRegistry);
        }

        // Account creation (registerAccount) requires initCode for deploying the smart account.
        // Profile updates (setProfileMetadata) do NOT require initCode — account already exists.
        bool isProfileUpdate = innerSelector == bytes4(0xde6808b6);
        if (!isProfileUpdate && userOp.initCode.length == 0) {
            revert PaymasterHubErrors.InvalidOnboardingRequest();
        }

        // Onboarding is paid from solidarity fund, so block when distribution is paused
        SolidarityFund storage solidarity = _getSolidarityStorage();
        if (solidarity.distributionPaused) revert PaymasterHubErrors.SolidarityDistributionIsPaused();

        // Check gas cost limit
        if (maxCost > onboarding.maxGasPerCreation) revert PaymasterHubErrors.GasTooHigh();

        // Every included onboarding attempt consumes the per-account lifetime allowance,
        // including failed calls. Zero preserves unlimited onboarding for legacy config.
        if (onboarding.maxOnboardingsPerAccount != 0) {
            mapping(address => uint8) storage counts = _getOnboardingCountsStorage();
            if (counts[account] >= onboarding.maxOnboardingsPerAccount) {
                revert PaymasterHubErrors.OnboardingLimitExceeded();
            }
            counts[account]++;
        }

        // Check daily rate limit
        uint32 today = uint32(block.timestamp / 1 days);
        if (today != onboarding.currentDay) {
            onboarding.currentDay = today;
            onboarding.attemptsToday = 0;
        }
        if (onboarding.attemptsToday >= onboarding.dailyCreationLimit) {
            revert PaymasterHubErrors.OnboardingDailyLimitExceeded();
        }
        onboarding.attemptsToday++;

        // Check solidarity fund has sufficient balance
        if (solidarity.balance < maxCost) revert PaymasterHubErrors.InsufficientFunds();
        solidarity.balance -= uint128(maxCost);

        // Subject key for onboarding is based on the account address (natural nonce)
        subjectKey = keccak256(abi.encodePacked(SUBJECT_TYPE_POA_ONBOARDING, bytes20(account)));
    }

    /// @dev Validates that onboarding callData is execute(registryAddress, 0, registerAccount(...) | setProfileMetadata(...)).
    /// @return innerSelector The validated inner function selector.
    function _validateOnboardingCallData(bytes calldata callData, address registry)
        private
        pure
        returns (bytes4 innerSelector)
    {
        if (registry == address(0)) revert PaymasterHubErrors.InvalidOnboardingRequest();
        bool valid;
        (valid, innerSelector) = PaymasterCalldataLib.parseExecuteCall(callData, registry);
        if (!valid) revert PaymasterHubErrors.InvalidOnboardingRequest();
        // Must call registerAccount(string) = 0xbff6de20 OR setProfileMetadata(bytes32) = 0xde6808b6
        if (innerSelector != bytes4(0xbff6de20) && innerSelector != bytes4(0xde6808b6)) {
            revert PaymasterHubErrors.InvalidOnboardingRequest();
        }
    }

    /// @notice Validate free org deployment eligibility (deploy config, lifetime + daily rate limits).
    function validateOrgDeployEligibility(PackedUserOperation calldata userOp, uint256 maxCost)
        external
        returns (bytes32 subjectKey)
    {
        address account = userOp.sender;
        OrgDeployConfig storage deployConfig = _getOrgDeployStorage();

        // Check feature is enabled
        if (!deployConfig.enabled) revert PaymasterHubErrors.OrgDeployDisabled();

        // No initCode for org deployment (account must already exist)
        if (userOp.initCode.length != 0) revert PaymasterHubErrors.InvalidOrgDeployRequest();

        // Validate calldata: must be execute(orgDeployerAddress, 0, ...)
        _validateOrgDeployCallData(userOp.callData, deployConfig.orgDeployer);

        // Org deploy is paid from solidarity fund, so block when distribution is paused
        SolidarityFund storage solidarity = _getSolidarityStorage();
        if (solidarity.distributionPaused) revert PaymasterHubErrors.SolidarityDistributionIsPaused();

        // Check gas cost limit
        if (maxCost > deployConfig.maxGasPerDeploy) revert PaymasterHubErrors.GasTooHigh();

        // Check per-account lifetime limit (optimistic increment for bundle safety)
        mapping(address => uint8) storage counts = _getOrgDeployCountsStorage();
        if (counts[account] >= deployConfig.maxDeploysPerAccount) revert PaymasterHubErrors.OrgDeployLimitExceeded();
        counts[account]++;

        // Check daily rate limit (same pattern as onboarding)
        uint32 today = uint32(block.timestamp / 1 days);
        if (today != deployConfig.currentDay) {
            deployConfig.currentDay = today;
            deployConfig.attemptsToday = 0;
        }
        if (deployConfig.attemptsToday >= deployConfig.dailyDeployLimit) {
            revert PaymasterHubErrors.OrgDeployDailyLimitExceeded();
        }
        deployConfig.attemptsToday++;

        // Check solidarity fund has sufficient balance
        if (solidarity.balance < maxCost) revert PaymasterHubErrors.InsufficientFunds();
        solidarity.balance -= uint128(maxCost);

        // Subject key based on account address
        subjectKey = keccak256(abi.encodePacked(SUBJECT_TYPE_ORG_DEPLOY, bytes20(account)));
    }

    /// @dev Validates that org deploy callData is execute(orgDeployerAddress, 0, ...).
    ///      Does NOT parse inner deployFullOrg params because the struct is complex and may change.
    function _validateOrgDeployCallData(bytes calldata callData, address orgDeployer) private pure {
        if (orgDeployer == address(0)) revert PaymasterHubErrors.InvalidOrgDeployRequest();
        (bool valid,) = PaymasterCalldataLib.parseExecuteCall(callData, orgDeployer);
        if (!valid) revert PaymasterHubErrors.InvalidOrgDeployRequest();
    }

    // ============ PostOp rebates ============

    /// @notice Update onboarding usage and return the bounded rebate to solidarity.
    function updateOnboardingUsage(uint256 actualGasCost, uint256 rebate, bool countAsCreation) external {
        SolidarityFund storage solidarity = _getSolidarityStorage();

        if (countAsCreation) {
            emit PaymasterHubErrors.OnboardingAccountCreated(address(0), actualGasCost);
        } else {
            // Refund the daily counter slot for failed operations (incremented during validation for bundle safety)
            OnboardingConfig storage onboarding = _getOnboardingStorage();
            if (onboarding.attemptsToday > 0) {
                onboarding.attemptsToday--;
            }
        }

        uint256 room = type(uint128).max - solidarity.balance;
        solidarity.balance += uint128(rebate < room ? rebate : room);
    }

    /// @notice Update org deploy usage and return the bounded rebate to solidarity.
    function updateOrgDeployUsage(address sender, uint256 actualGasCost, uint256 rebate, bool countAsDeployment)
        external
    {
        SolidarityFund storage solidarity = _getSolidarityStorage();

        if (countAsDeployment) {
            // Per-account counter already incremented during validation (bundle safety).
            // Just emit the event.
            emit PaymasterHubErrors.OrgDeploymentSponsored(sender, actualGasCost);
        } else {
            // Refund both counters for failed operations (incremented during validation for bundle safety)
            mapping(address => uint8) storage counts = _getOrgDeployCountsStorage();
            if (counts[sender] > 0) {
                counts[sender]--;
            }
            OrgDeployConfig storage deployConfig = _getOrgDeployStorage();
            if (deployConfig.attemptsToday > 0) {
                deployConfig.attemptsToday--;
            }
        }

        uint256 room = type(uint128).max - solidarity.balance;
        solidarity.balance += uint128(rebate < room ? rebate : room);
    }
}
