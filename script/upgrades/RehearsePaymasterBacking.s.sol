// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {PaymasterHub} from "../../src/PaymasterHub.sol";
import {PaymasterHubErrors} from "../../src/libs/PaymasterHubErrors.sol";

interface IPaymasterController {
    function owner() external view returns (address);
    function poaManager() external view returns (PoaManager);
    function upgradeBeaconLocal(string calldata kind, address candidate, string calldata version) external;
    function upgradeBeaconDirect(string calldata kind, address candidate, string calldata version) external;
    function adminCall(address target, bytes calldata data) external returns (bytes memory);
}

interface IRehearsalEntryPoint {
    function depositTo(address account) external payable;
}

/// @notice Rehearse migration against the independently reconciled historical organization set.
/// Read the shortfall in native wei. An underfunded ledger must reject activation on the fork.
contract RehearsePaymasterBacking is SecurityCandidateStaging {
    bytes32 private constant TYPE_ID = keccak256("PaymasterHub");
    address private constant PREVIOUS = 0xC0137F27de9E16875dc309f512D61169E46BDE6f;
    bytes32 private constant PREVIOUS_HASH = 0x6ece274d00065a764a9881444491858e0b1613c22fd185310f55822494b5eaaf;
    bytes32 private constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);

    function run(string calldata plan, bytes32 digest, bytes32[] calldata ids, bytes32 reconciliation)
        external
        returns (uint256 shortfall)
    {
        return _rehearse(plan, digest, ids, reconciliation, false);
    }

    /// @notice Measure the original shortfall, test rejection, then deposit exactly that amount
    /// from the incumbent signer's fork balance and check the resulting ledger. No live signing.
    function rehearseFunding(string calldata plan, bytes32 digest, bytes32[] calldata ids, bytes32 reconciliation)
        external
        returns (uint256 originalShortfall)
    {
        return _rehearse(plan, digest, ids, reconciliation, true);
    }

    function _rehearse(
        string calldata plan,
        bytes32 digest,
        bytes32[] calldata ids,
        bytes32 reconciliation,
        bool testFunding
    ) private returns (uint256 shortfall) {
        vm.activeFork();
        Entry[] memory entries = _plan(plan, digest);
        bool home = block.chainid == 42161;
        IPaymasterController controller = IPaymasterController(
            home ? 0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71 : 0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06
        );
        PaymasterHub proxy = PaymasterHub(
            payable(home ? 0xD6659bCaFAdCB9CC2F57B7aE923c7F1Ca4438a11 : 0xdEf1038C297493c0b5f82F0CDB49e929B53B4108)
        );
        PoaManager manager = controller.poaManager();
        require(
            controller.owner() == SIGNER && manager.owner() == address(controller)
                && proxy.POA_MANAGER() == address(manager) && PREVIOUS.codehash == PREVIOUS_HASH
                && manager.getCurrentImplementationById(TYPE_ID) == PREVIOUS
                && address(uint160(uint256(vm.load(address(proxy), BEACON_SLOT)))) == manager.getBeaconById(TYPE_ID),
            "unexpected paymaster predecessor or controller"
        );
        vm.startPrank(SIGNER);
        _stage(entries);
        address candidate;
        for (uint256 i; i < entries.length; ++i) {
            if (keccak256(bytes(entries[i].name)) != TYPE_ID) continue;
            candidate = entries[i].predicted;
            if (home) controller.upgradeBeaconLocal("PaymasterHub", candidate, entries[i].version);
            else controller.upgradeBeaconDirect("PaymasterHub", candidate, entries[i].version);
            break;
        }
        require(candidate != address(0) && manager.getCurrentImplementationById(TYPE_ID) == candidate, "upgrade failed");
        shortfall = _activate(controller, proxy, ids, reconciliation);
        if (testFunding && shortfall > 0) {
            uint256 beforeBalance = SIGNER.balance;
            require(beforeBalance >= shortfall, "fork signer cannot fund observed shortfall");
            IRehearsalEntryPoint(proxy.ENTRY_POINT()).depositTo{value: shortfall}(address(proxy));
            require(SIGNER.balance == beforeBalance - shortfall, "fork funding did not debit signer");
            require(_activate(controller, proxy, ids, reconciliation) == 0, "fork top-up failed");
        }
        vm.stopPrank();
    }

    function _activate(
        IPaymasterController controller,
        PaymasterHub proxy,
        bytes32[] calldata ids,
        bytes32 reconciliation
    ) private returns (uint256 shortfall) {
        (bool active, uint256 ledger, uint256 solidarity, uint256 deposit) = proxy.getLiquidity();
        require(!active && ledger == 0 && ids.length != 0, "expected inactive legacy ledger");
        bytes32 observed = keccak256(abi.encode(block.chainid, address(proxy), proxy.ENTRY_POINT(), solidarity));
        uint256 claims;
        for (uint256 i; i < ids.length; ++i) {
            require(i == 0 || ids[i - 1] < ids[i], "expected sorted distinct ids");
            PaymasterHub.OrgFinancials memory row = proxy.getOrgFinancials(ids[i]);
            if (row.deposited > row.spent) claims += uint256(row.deposited) - row.spent;
            observed = keccak256(abi.encode(observed, ids[i], uint256(row.deposited), uint256(row.spent)));
        }
        require(observed == reconciliation, "snapshot differs");
        uint256 required = claims + solidarity;
        shortfall = required > deposit ? required - deposit : 0;
        (bool ok, bytes memory reason) = address(controller)
            .call(
                abi.encodeCall(
                    controller.adminCall,
                    (address(proxy), abi.encodeCall(proxy.initializeLiquidity, (ids, reconciliation)))
                )
            );
        uint256 finalFund;
        uint256 finalDeposit;
        (active, ledger, finalFund, finalDeposit) = proxy.getLiquidity();
        require(finalFund == solidarity && finalDeposit == deposit, "fund or deposit changed");
        if (shortfall == 0) {
            require(ok && active && ledger == claims, "ledger activation failed");
        } else {
            require(
                !ok && reason.length == 4 && bytes4(reason) == PaymasterHubErrors.InsufficientFunds.selector && !active
                    && ledger == 0,
                "unexpected underfunded activation outcome"
            );
        }
    }
}
