// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {CctpCashOutOrder, BASE_CCTP_V1_MESSENGER} from "../script/cashout/DeployCashOutRelay.s.sol";

contract CashOutCctpOrderTest is Test, CctpCashOutOrder {
    uint256 private constant BURNER_KEY = 0xA17;
    uint256 private constant AMOUNT = 10e6;
    address private constant RELAY = address(0x1000);
    address private constant DEPOSITOR = address(0x2000);

    function _makeOrder() private pure returns (Order memory order) {
        bytes32 relayWord = bytes32(uint256(uint160(RELAY)));
        order.message = abi.encodePacked(
            uint32(0),
            ARBITRUM_DOMAIN,
            BASE_DOMAIN,
            uint64(123),
            bytes32(uint256(uint160(ARB_TOKEN_MESSENGER))),
            bytes32(uint256(uint160(BASE_CCTP_V1_MESSENGER))),
            relayWord,
            uint32(0),
            bytes32(uint256(uint160(ARB_USDC))),
            relayWord,
            AMOUNT,
            bytes32(uint256(uint160(vm.addr(BURNER_KEY))))
        );
        order.amount = AMOUNT;
        order.relay = RELAY;
        order.params.depositor = DEPOSITOR;
        order.params.payeeDetailsHash = keccak256("test payee");
    }

    function testOrderBindsOriginalBurnAndSeparateDepositor() external pure {
        Order memory order = _makeOrder();
        address burner = validateOrderMessage(order);
        assertEq(burner, vm.addr(BURNER_KEY));
        assertEq(order.params.depositor, DEPOSITOR);
        bytes32 digest = orderDigest(order);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BURNER_KEY, digest);
        assertEq(ECDSA.recover(digest, v, r, s), burner);

        order.params.depositor = address(0x3000);
        assertNotEq(ECDSA.recover(orderDigest(order), v, r, s), burner);
        order.params.depositor = DEPOSITOR;
        order.params.payeeDetailsHash = keccak256("different payee");
        assertNotEq(ECDSA.recover(orderDigest(order), v, r, s), burner);
    }

    function testOrderRejectsAmountDifferentFromBurn() external {
        Order memory order = _makeOrder();
        order.amount++;
        vm.expectRevert(bytes("burn does not match order route or amount"));
        this.validateForTest(order);
    }

    function validateForTest(Order memory order) external pure {
        validateOrderMessage(order);
    }
}
