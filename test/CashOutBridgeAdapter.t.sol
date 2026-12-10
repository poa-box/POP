// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {CashOutRelay} from "../src/cashout/CashOutRelay.sol";
import {CashOutBridgeAdapter} from "../src/cashout/CashOutBridgeAdapter.sol";
import {MockUSDC, MockEscrow} from "./CashOutRelay.t.sol";

contract MockPullBridgeExecutor {
    function deliver(CashOutBridgeAdapter adapter, bytes32 id, address token, uint256 amount, bytes calldata envelope)
        external
    {
        MockUSDC(token).approve(address(adapter), amount);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        adapter.executeData(id, amounts, tokens, envelope);
    }
}

contract CashOutBridgeAdapterTest is Test {
    uint256 private constant VERIFIER_KEY = 0xA111;
    uint256 private constant AMOUNT = 10e6;
    address private constant DEPOSITOR = address(0xCAFE);
    bytes32 private constant REQUEST_ID = keccak256("bridge request");
    uint256 private constant RELAY_STORAGE = 0x5e1d474c2191273291863dae5eebbfef4e74420e222e3e07d1ee3a5353725436;

    MockUSDC private token;
    MockEscrow private escrow;
    CashOutRelay private relay;
    CashOutBridgeAdapter private adapter;
    MockPullBridgeExecutor private executor;

    function setUp() public {
        token = new MockUSDC();
        escrow = new MockEscrow();
        CashOutRelay implementation = new CashOutRelay();
        relay = CashOutRelay(
            payable(address(
                    new ERC1967Proxy(
                        address(implementation),
                        abi.encodeCall(
                            CashOutRelay.initialize, (address(escrow), address(token), address(0), address(this))
                        )
                    )
                ))
        );
        executor = new MockPullBridgeExecutor();
        adapter = new CashOutBridgeAdapter(relay, address(executor), vm.addr(VERIFIER_KEY));
        relay.setFundedBridgeExecutor(address(adapter));
    }

    function testCallbackSettlesExactDeliveryAndLeavesUnallocatedBalances() public {
        token.mint(address(executor), AMOUNT);
        token.mint(address(adapter), 7e6);
        token.mint(address(relay), 8e6);
        bytes memory payload = _payload(DEPOSITOR);
        executor.deliver(adapter, REQUEST_ID, address(token), AMOUNT, _envelope(payload, payload));

        (address depositor, uint256 amount,,,,) = escrow.deposits(0);
        assertEq(depositor, DEPOSITOR);
        assertEq(amount, AMOUNT);
        assertEq(token.balanceOf(address(adapter)), 7e6);
        assertEq(token.balanceOf(address(relay)), 8e6);
        assertEq(token.allowance(address(adapter), address(relay)), 0);
        assertEq(token.allowance(address(executor), address(adapter)), 0);
    }

    function testCallbackRejectsChangedRecipientPayload() public {
        token.mint(address(executor), AMOUNT);
        bytes memory envelope = _envelope(_payload(DEPOSITOR), _payload(address(0xBEEF)));
        vm.expectRevert(CashOutBridgeAdapter.InvalidAuthorization.selector);
        executor.deliver(adapter, REQUEST_ID, address(token), AMOUNT, envelope);
        assertEq(token.balanceOf(address(executor)), AMOUNT);
        assertEq(escrow.depositCount(), 0);
    }

    function testRecoveredLegacyFailureRemainsProcessedAcrossAdapterRetry() public {
        // Seed the prior namespaced implementation's two recovery mappings and liability.
        vm.store(
            address(relay), keccak256(abi.encode(REQUEST_ID, RELAY_STORAGE + 5)), bytes32(uint256(uint160(DEPOSITOR)))
        );
        vm.store(address(relay), keccak256(abi.encode(REQUEST_ID, RELAY_STORAGE + 6)), bytes32(AMOUNT));
        vm.store(address(relay), bytes32(RELAY_STORAGE + 7), bytes32(AMOUNT));
        token.mint(address(relay), AMOUNT);

        vm.prank(DEPOSITOR);
        relay.recoverFailed(REQUEST_ID);
        assertTrue(relay.isDeliveryProcessed(REQUEST_ID));
        assertEq(token.balanceOf(DEPOSITOR), AMOUNT);
        token.mint(address(executor), AMOUNT);
        bytes memory payload = _payload(DEPOSITOR);
        bytes memory envelope = _envelope(payload, payload);
        vm.expectRevert(CashOutRelay.DeliveryAlreadyProcessed.selector);
        executor.deliver(adapter, REQUEST_ID, address(token), AMOUNT, envelope);
        assertEq(token.balanceOf(address(executor)), AMOUNT);
    }

    function testNamespacedUpgradePreservesRecoveriesAndHistoricalMarkers() public {
        relay.setFundedBridgeExecutor(address(0));
        bytes32[] memory history = new bytes32[](1);
        history[0] = keccak256("cleared historical delivery");
        relay.markLegacyDeliveriesProcessed(history);

        escrow.setRevert(true, "mock escrow failure");
        token.mint(address(this), AMOUNT);
        token.approve(address(relay), AMOUNT);
        bytes32 failure =
            relay.createFundedDeposit(AMOUNT, abi.decode(_payload(DEPOSITOR), (CashOutRelay.CashOutParams)));
        token.mint(address(relay), 11);
        relay.transferOwnership(DEPOSITOR);
        CashOutRelay implementation = new CashOutRelay();
        relay.upgradeToAndCall(address(implementation), abi.encodeCall(CashOutRelay.checkUpgradeState, (AMOUNT)));

        assertEq(relay.quarantinedUsdc(), 11);
        assertEq(relay.pendingOwner(), DEPOSITOR);
        assertEq(relay.failedDepositor(failure), DEPOSITOR);
        assertEq(relay.failedAmount(failure), AMOUNT);
        assertEq(relay.depositNonce(), 1);
        assertTrue(relay.isDeliveryProcessed(history[0]));
        assertEq(relay.fundedBridgeExecutor(), address(0));
        token.mint(address(relay), 1);
        relay.activateFundedBridgeExecutor(address(adapter), AMOUNT);
        assertEq(relay.quarantinedUsdc(), 12);
        assertEq(relay.fundedBridgeExecutor(), address(adapter));
        vm.prank(DEPOSITOR);
        relay.recoverFailed(failure);
        assertEq(token.balanceOf(address(relay)), 12);
        assertEq(relay.quarantinedUsdc(), 12);
    }

    function _payload(address depositor) private pure returns (bytes memory) {
        return abi.encode(
            CashOutRelay.CashOutParams({
                depositor: depositor,
                paymentMethod: keccak256("venmo"),
                payeeDetailsHash: keccak256("payee"),
                fiatCurrency: keccak256("USD"),
                conversionRate: 1e18,
                minIntentAmount: AMOUNT,
                maxIntentAmount: AMOUNT
            })
        );
    }

    function _envelope(bytes memory signedPayload, bytes memory payload) private view returns (bytes memory) {
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = adapter.deliveryDigest(REQUEST_ID, AMOUNT, keccak256(signedPayload), deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(VERIFIER_KEY, digest);
        return abi.encode(payload, deadline, abi.encodePacked(r, s, v));
    }
}
