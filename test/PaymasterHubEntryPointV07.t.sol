// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {PaymasterHub} from "../src/PaymasterHub.sol";
import {PackedUserOperation, UserOpLib} from "../src/interfaces/PackedUserOperation.sol";
import {MockHats} from "./PaymasterHubSolidarity.t.sol";

interface IEntryPointV07 {
    function handleOps(PackedUserOperation[] calldata ops, address payable beneficiary) external;
}

contract PaymasterTestAccount {
    uint256 public completed;
    PaymasterHub private withdrawalHub;
    bytes32 private withdrawalOrg;

    function configureWithdrawals(PaymasterHub hub, bytes32 org) external {
        withdrawalHub = hub;
        withdrawalOrg = org;
    }

    function validateUserOp(PackedUserOperation calldata, bytes32, uint256) external pure returns (uint256) {
        return 0;
    }

    function execute(address target, uint256, bytes calldata data) external {
        if (abi.decode(data[4:], (bool))) revert();
        completed++;
        if (address(withdrawalHub) != address(0) && target == address(this)) {
            withdrawalHub.withdrawOrgDeposit(withdrawalOrg, payable(address(this)), 1 gwei);
            PoaManager(withdrawalHub.POA_MANAGER())
                .adminCall(
                    address(withdrawalHub),
                    abi.encodeCall(PaymasterHub.withdrawSolidarity, (payable(address(this)), 1 gwei))
                );
        }
    }

    receive() external payable {}
}

contract PaymasterHubEntryPointV07Test is Test {
    address private constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;

    function testV07BundleClaimsRemainBackedAfterSuccessAndOrdinaryRevert() public {
        _runBundle(false);
    }

    function testV07CallbackFailureKeepsPrefundAndSkipsSecondCallback() public {
        _runBundle(true);
    }

    function _runBundle(bool failCallback) private {
        bytes memory runtime = vm.parseBytes(vm.trim(vm.readFile("test/fixtures/entrypoint-v07-runtime.hex")));
        assertEq(keccak256(runtime), 0x8db5ff695839d655407cc8490bb7a5d82337a86a6b39c3f0258aa6c3b582fc58);
        vm.etch(ENTRY_POINT, runtime);

        MockHats hats = new MockHats();
        PoaManager manager = new PoaManager(address(0));
        PaymasterHub hub = PaymasterHub(
            payable(address(
                    new ERC1967Proxy(
                        address(new PaymasterHub()),
                        abi.encodeCall(PaymasterHub.initialize, (ENTRY_POINT, address(hats), address(manager)))
                    )
                ))
        );
        PaymasterTestAccount account = new PaymasterTestAccount();
        bytes32 org = keccak256("v0.7 settlement");
        bytes32 subject = bytes32(uint256(uint160(address(account))));
        bytes4 selector = bytes4(keccak256("example(bool)"));
        hats.mintHat(1, address(this));
        hats.mintHat(1, address(account));
        manager.adminCall(address(hub), abi.encodeCall(PaymasterHub.registerOrg, (org, 1, 1)));
        bytes32 graceOrg = keccak256("unfunded org");
        manager.adminCall(address(hub), abi.encodeCall(PaymasterHub.registerOrg, (graceOrg, 1, 1)));
        hub.setRule(graceOrg, address(account), selector, true, 0);
        hub.setBudget(graceOrg, keccak256(abi.encodePacked(uint8(0), subject)), 1 ether, 1 days);
        hub.setRule(org, address(account), selector, true, 0);
        hub.setBudget(org, keccak256(abi.encodePacked(uint8(0), subject)), 1 ether, 1 days);
        hub.depositForOrg{value: 1 ether}(org);
        hub.donateToSolidarity{value: 1 ether}();
        manager.adminCall(address(hub), abi.encodeCall(PaymasterHub.unpauseSolidarityDistribution, ()));
        address orgDeployer = makeAddr("orgDeployer");
        manager.adminCall(
            address(hub), abi.encodeCall(PaymasterHub.setOrgDeployConfig, (1 ether, 10, 2, true, orgDeployer))
        );
        manager.transferOwnership(address(account));
        account.configureWithdrawals(hub, org);
        if (failCallback) {
            vm.expectCall(address(hub), abi.encodePacked(hub.postOp.selector), 3);
            vm.mockCallRevert(
                address(hub),
                abi.encodePacked(hub.postOp.selector),
                abi.encodeWithSignature("Error(string)", "test callback failure")
            );
        }

        PackedUserOperation[] memory ops = new PackedUserOperation[](3);
        for (uint256 i; i < ops.length; i++) {
            bool global = i == 2;
            ops[i] = PackedUserOperation({
                sender: address(account),
                nonce: i,
                initCode: "",
                callData: abi.encodeCall(
                    account.execute,
                    (global ? orgDeployer : address(account), 0, abi.encodeWithSelector(selector, i == 1))
                ),
                accountGasLimits: UserOpLib.packAccountGasLimits(150_000, 200_000),
                preVerificationGas: 60_000,
                gasFees: UserOpLib.packGasFees(1 gwei, 1 gwei),
                paymasterAndData: abi.encodePacked(
                    address(hub),
                    uint128(200_000),
                    uint128(80_000),
                    uint8(1),
                    i == 0 ? org : (global ? bytes32(0) : graceOrg),
                    global ? uint8(4) : uint8(0),
                    global ? bytes32(0) : subject,
                    uint32(0)
                ),
                signature: ""
            });
        }

        address payable beneficiary = payable(makeAddr("beneficiary"));
        vm.recordLogs();
        IEntryPointV07(ENTRY_POINT).handleOps(ops, beneficiary);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 settlements;
        uint256 billed;
        uint256 fees;
        uint256 deploymentBill;
        uint256 receipts;
        uint256 callbackFailures;
        for (uint256 i; i < logs.length; i++) {
            bytes32 topic = logs[i].topics[0];
            if (
                logs[i].emitter == address(hub)
                    && topic == keccak256("OrgSpendingRecorded(bytes32,uint256,uint256,uint256)")
            ) {
                (uint256 fromOrg, uint256 fromFund, uint256 fee) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                settlements++;
                billed += fromOrg + fromFund;
                fees += fee;
            }
            if (logs[i].emitter == address(hub) && topic == keccak256("OrgDeploymentSponsored(address,uint256)")) {
                deploymentBill = abi.decode(logs[i].data, (uint256));
                billed += deploymentBill;
                settlements++;
            }
            if (
                logs[i].emitter == ENTRY_POINT
                    && topic == keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)")
            ) {
                (,, uint256 charge,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                receipts += charge;
            }
            if (
                logs[i].emitter == ENTRY_POINT
                    && topic == keccak256("PostOpRevertReason(bytes32,address,uint256,bytes)")
            ) {
                callbackFailures++;
            }
        }

        uint256 withdrawn = failCallback ? 0 : 2 gwei;
        (bool ready, uint256 orgClaims, uint256 fundClaims, uint256 deposit) = hub.getLiquidity();
        assertTrue(ready);
        assertEq(account.completed(), failCallback ? 0 : 2);
        assertEq(address(account).balance, withdrawn);
        assertEq(receipts, beneficiary.balance);
        assertEq(deposit + receipts + withdrawn, 2 ether);
        assertGe(deposit, orgClaims + fundClaims);
        if (failCallback) {
            assertEq(callbackFailures, 3);
            assertEq(settlements, 0);
            assertEq(orgClaims, 1 ether - 690_000 gwei);
            assertEq(fundClaims, 1 ether - 2 * 690_000 gwei);
        } else {
            assertEq(callbackFailures, 0);
            assertEq(settlements, 3);
            assertGt(fees, 0);
            uint256 fundedBill = hub.getOrgFinancials(org).spent - fees;
            assertEq(fees, fundedBill * hub.getSolidarityFund().feePercentageBps / 10_000);
            assertGt(deploymentBill, 0);
            assertEq(
                1 ether - 1 gwei - fundClaims + fees,
                hub.getOrgFinancials(graceOrg).solidarityUsedThisPeriod + deploymentBill
            );
            assertGe(billed, receipts);
            assertEq(2 ether - withdrawn - orgClaims - fundClaims, billed);
            assertEq(deposit - orgClaims - fundClaims, billed - receipts);
        }
    }
}
