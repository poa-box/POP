// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {CashOutRelay} from "./CashOutRelay.sol";

/// @notice Destination adapter for a verified executor capable of exact per-delivery approval.
/// @dev The verifier must independently check the finalized bridge request and original cash-out order
///      before signing. The executor must hold the delivery and approve the adapter in the callback
///      transaction. The adapter never allocates an existing token balance to a delivery.
contract CashOutBridgeAdapter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    CashOutRelay public immutable relay;
    IERC20 public immutable token;
    address public immutable executor;
    address public immutable verifier;

    error InvalidConfiguration();
    error InvalidDelivery();
    error InvalidAuthorization();
    error InexactFunding();

    constructor(CashOutRelay relay_, address executor_, address verifier_) {
        if (address(relay_).code.length == 0 || executor_.code.length == 0 || verifier_ == address(0)) {
            revert InvalidConfiguration();
        }
        IERC20 token_ = IERC20(relay_.usdc());
        if (address(token_).code.length == 0) revert InvalidConfiguration();
        relay = relay_;
        token = token_;
        executor = executor_;
        verifier = verifier_;
    }

    function deliveryDigest(bytes32 requestHash, uint256 amount, bytes32 payloadHash, uint256 deadline)
        public
        view
        returns (bytes32)
    {
        return MessageHashUtils.toEthSignedMessageHash(
            keccak256(
                abi.encode(
                    "POA cash-out bridge delivery v1",
                    block.chainid,
                    address(this),
                    address(relay),
                    executor,
                    requestHash,
                    address(token),
                    amount,
                    payloadHash,
                    deadline
                )
            )
        );
    }

    /// @param envelope ABI encoding of (bytes relayPayload, uint256 deadline, bytes signature).
    function executeData(
        bytes32 requestHash,
        uint256[] calldata amounts,
        address[] calldata tokens,
        bytes calldata envelope
    ) external payable nonReentrant {
        if (
            msg.sender != executor || msg.value != 0 || requestHash == bytes32(0) || amounts.length != 1
                || tokens.length != 1 || amounts[0] == 0 || tokens[0] != address(token)
        ) {
            revert InvalidDelivery();
        }

        (bytes memory payload, uint256 deadline, bytes memory signature) = abi.decode(envelope, (bytes, uint256, bytes));
        uint256 amount = amounts[0];
        if (
            block.timestamp > deadline
                || !SignatureChecker.isValidSignatureNow(
                    verifier, deliveryDigest(requestHash, amount, keccak256(payload), deadline), signature
                )
        ) revert InvalidAuthorization();

        uint256 beforeBalance = token.balanceOf(address(this));
        if (token.allowance(msg.sender, address(this)) != amount) revert InexactFunding();
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != beforeBalance + amount) revert InexactFunding();
        token.forceApprove(address(relay), amount);
        relay.executeFundedDelivery(requestHash, amounts, tokens, payload);
        token.forceApprove(address(relay), 0);
        // The guarded delivery must preserve the adapter's starting balance, including any unrelated funds.
        // slither-disable-next-line reentrancy-balance
        if (token.balanceOf(address(this)) != beforeBalance) revert InexactFunding();
    }
}
