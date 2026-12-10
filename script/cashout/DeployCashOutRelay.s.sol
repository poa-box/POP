// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "forge-std/console.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {CashOutRelay} from "../../src/cashout/CashOutRelay.sol";

// Deploy CashOutRelay on Base + initiate CCTP cashout from Arbitrum.
//
// Addresses:
//   USDC (Arbitrum):        0xaf88d065e77c8cC2239327C5EDb3A432268e5831
//   USDC (Base):            0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
//   CCTP TokenMessenger:    0x19330d10D9Cc8751218eaf51E8885D058642E08A (Arbitrum)
//   CCTP MessageTransmitter:0xAD09780d193884d503182aD4588450C416D6F9D4 (Base)
//   ZKP2P EscrowV2:         0x777777779d229cdF3110e9de47943791c26300Ef (Base)
//   CCTP Base domain:       6

address constant BASE_CCTP_V1_TRANSMITTER = 0xAD09780d193884d503182aD4588450C416D6F9D4;
address constant BASE_CCTP_V1_MESSENGER = 0x1682Ae6375C4E4A97e4B583BC394c861A46D8962;

interface ICctpV1TokenMessenger {
    function localMessageTransmitter() external view returns (address);
    function remoteTokenMessengers(uint32 domain) external view returns (bytes32);
}

interface ICctpV1TransmitterStatus {
    function paused() external view returns (bool);
}

/**
 * @title Step1_DeployRelayOnBase
 * @notice Deploy CashOutRelay behind UUPS proxy on Base.
 *
 *   FOUNDRY_PROFILE=production forge script \
 *     script/cashout/DeployCashOutRelay.s.sol:Step1_DeployRelayOnBase \
 *     --rpc-url base --broadcast --slow \
 *     --private-key $DEPLOYER_PRIVATE_KEY
 */
contract Step1_DeployRelayOnBase is Script {
    address constant ESCROW = 0x777777779d229cdF3110e9de47943791c26300Ef;
    address constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function run() public {
        uint256 deployerKey = vm.envOr("PRIVATE_KEY", uint256(0));
        if (deployerKey == 0) deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        console.log("\n=== Deploy CashOutRelay on Base ===");
        console.log("Deployer:", deployer);

        vm.startBroadcast(deployerKey);

        CashOutRelay impl = new CashOutRelay();
        bytes memory initData = abi.encodeWithSelector(
            CashOutRelay.initialize.selector, ESCROW, BASE_USDC, BASE_CCTP_V1_TRANSMITTER, deployer
        );
        address proxy = address(new ERC1967Proxy(address(impl), initData));

        vm.stopBroadcast();

        console.log("Implementation:", address(impl));
        console.log("Proxy:", proxy);
        console.log("\nNext: Run Step2 on Arbitrum with RELAY_ADDRESS=%s", proxy);
    }
}

abstract contract CctpCashOutOrder is Script {
    address internal constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant ARB_TOKEN_MESSENGER = 0x19330d10D9Cc8751218eaf51E8885D058642E08A;
    uint32 internal constant ARBITRUM_DOMAIN = 3;
    uint32 internal constant BASE_DOMAIN = 6;
    uint256 internal constant BASE_CHAIN_ID = 8453;

    struct Order {
        address relay;
        uint256 amount;
        bytes message;
        CashOutRelay.CashOutParams params;
    }

    function loadOrder() internal view returns (Order memory order, address burner) {
        order.relay = vm.envAddress("RELAY_ADDRESS");
        order.message = vm.envBytes("CCTP_MESSAGE");
        order.amount = vm.envUint("CASHOUT_AMOUNT");
        order.params = CashOutRelay.CashOutParams({
            depositor: vm.envAddress("CASHOUT_DEPOSITOR"),
            paymentMethod: keccak256(bytes("venmo")),
            payeeDetailsHash: vm.envBytes32("PAYEE_DETAILS_HASH"),
            fiatCurrency: keccak256(bytes("USD")),
            conversionRate: vm.envUint("CASHOUT_CONVERSION_RATE"),
            minIntentAmount: order.amount,
            maxIntentAmount: order.amount
        });
        burner = validateOrderMessage(order);
        require(
            order.params.depositor != address(0) && order.params.payeeDetailsHash != bytes32(0)
                && order.params.conversionRate != 0,
            "invalid settlement details"
        );
    }

    function validateOrderMessage(Order memory order) internal pure returns (address burner) {
        bytes memory message = order.message;
        require(message.length == 248, "expected CCTP V1 burn message");

        uint256 route;
        bytes32 sourceMessenger;
        bytes32 destinationMessenger;
        bytes32 destinationCaller;
        uint32 bodyVersion;
        bytes32 burnToken;
        bytes32 mintRecipient;
        uint256 burnAmount;
        bytes32 burnSender;
        assembly ("memory-safe") {
            let data := add(message, 32)
            route := shr(160, mload(data))
            sourceMessenger := mload(add(data, 20))
            destinationMessenger := mload(add(data, 52))
            destinationCaller := mload(add(data, 84))
            bodyVersion := shr(224, mload(add(data, 116)))
            burnToken := mload(add(data, 120))
            mintRecipient := mload(add(data, 152))
            burnAmount := mload(add(data, 184))
            burnSender := mload(add(data, 216))
        }
        bytes32 relayWord = bytes32(uint256(uint160(order.relay)));
        require(
            route == ((uint256(ARBITRUM_DOMAIN) << 32) | BASE_DOMAIN) && bodyVersion == 0
                && sourceMessenger == bytes32(uint256(uint160(ARB_TOKEN_MESSENGER)))
                && destinationMessenger == bytes32(uint256(uint160(BASE_CCTP_V1_MESSENGER)))
                && burnToken == bytes32(uint256(uint160(ARB_USDC))) && order.relay != address(0)
                && destinationCaller == relayWord && mintRecipient == relayWord && order.amount != 0
                && burnAmount == order.amount,
            "burn does not match order route or amount"
        );
        require(uint256(burnSender) != 0 && uint256(burnSender) <= type(uint160).max, "invalid burn sender");
        burner = address(uint160(uint256(burnSender)));
    }

    function orderDigest(Order memory order) internal pure returns (bytes32) {
        return MessageHashUtils.toEthSignedMessageHash(
            keccak256(
                abi.encode(
                    "POA CCTP cash-out order v1",
                    BASE_CHAIN_ID,
                    order.relay,
                    keccak256(order.message),
                    order.amount,
                    order.params
                )
            )
        );
    }
}

/**
 * @title Step2_InitiateCashOut
 * @notice Burn USDC on Arbitrum via CCTP. Mints to the CashOutRelay on Base.
 *
 *   RELAY_ADDRESS=0x... FOUNDRY_PROFILE=production forge script \
 *     script/cashout/DeployCashOutRelay.s.sol:Step2_InitiateCashOut \
 *     --rpc-url arbitrum --broadcast --slow \
 *     --private-key $DEPLOYER_PRIVATE_KEY
 */
contract Step2_InitiateCashOut is CctpCashOutOrder {
    function run() public {
        uint256 deployerKey = vm.envOr("PRIVATE_KEY", uint256(0));
        if (deployerKey == 0) deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address relayOnBase = vm.envAddress("RELAY_ADDRESS");
        uint256 amount = vm.envOr("CASHOUT_AMOUNT", uint256(10_000000)); // default 10 USDC

        require(block.chainid == 42161 && relayOnBase != address(0) && amount != 0, "invalid burn configuration");
        // V1 is in phase-out. Verify both chain contracts, attestation service and destination
        // escrow against the intended route before initiating a new burn.
        require(vm.envBytes32("CCTP_ROUTE_VERIFICATION_HASH") != bytes32(0), "verify CCTP V1 route first");
        require(ARB_TOKEN_MESSENGER.code.length != 0, "missing CCTP V1 messenger");
        ICctpV1TokenMessenger messenger = ICctpV1TokenMessenger(ARB_TOKEN_MESSENGER);
        require(
            messenger.remoteTokenMessengers(BASE_DOMAIN) == bytes32(uint256(uint160(BASE_CCTP_V1_MESSENGER)))
                && !ICctpV1TransmitterStatus(messenger.localMessageTransmitter()).paused(),
            "Arbitrum CCTP V1 route unavailable"
        );
        console.log("\n=== Initiate CCTP Burn (Arbitrum -> Base) ===");
        console.log("Amount:", amount);
        console.log("Relay on Base:", relayOnBase);
        console.log("Mint recipient (bytes32):", vm.toString(bytes32(uint256(uint160(relayOnBase)))));

        vm.startBroadcast(deployerKey);

        // Approve USDC to TokenMessenger
        require(IERC20(ARB_USDC).approve(ARB_TOKEN_MESSENGER, amount), "USDC approval failed");

        // Restrict destination message submission to the relay itself.
        (bool ok, bytes memory ret) = ARB_TOKEN_MESSENGER.call(
            abi.encodeWithSignature(
                "depositForBurnWithCaller(uint256,uint32,bytes32,address,bytes32)",
                amount,
                BASE_DOMAIN,
                bytes32(uint256(uint160(relayOnBase))),
                ARB_USDC,
                bytes32(uint256(uint160(relayOnBase)))
            )
        );
        require(ok, "depositForBurn failed");

        // The return value is the nonce
        uint64 nonce = abi.decode(ret, (uint64));

        vm.stopBroadcast();

        console.log("CCTP burn nonce:", nonce);
        console.log("Wait for Circle to attest the burn.");
        console.log("Retrieve the attestation using the keccak256 hash of the emitted CCTP message.");
        console.log("Have the burn signer run SignCctpCashOutOrder on the emitted message before Step3.");
    }
}

/// @notice Sign off-chain after extracting the original CCTP V1 MessageSent bytes from the burn receipt.
contract SignCctpCashOutOrder is CctpCashOutOrder {
    function run() external view {
        (Order memory order, address burner) = loadOrder();
        uint256 burnerKey = vm.envUint("CASHOUT_BURNER_PRIVATE_KEY");
        require(vm.addr(burnerKey) == burner, "signer did not initiate burn");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(burnerKey, orderDigest(order));
        console.log("CCTP_ORDER_SIGNATURE:");
        console.logBytes(abi.encodePacked(r, s, v));
    }
}

/// @notice Submit the attestation and the burner's signed settlement order on Base.
contract Step3_CompleteCashOut is CctpCashOutOrder {
    function run() external {
        require(block.chainid == BASE_CHAIN_ID, "Base only");
        (Order memory order, address burner) = loadOrder();
        require(
            ECDSA.recover(orderDigest(order), vm.envBytes("CCTP_ORDER_SIGNATURE")) == burner,
            "invalid cash-out order signature"
        );

        CashOutRelay relay = CashOutRelay(payable(order.relay));
        require(
            relay.cctpMessageTransmitter() == BASE_CCTP_V1_TRANSMITTER && BASE_CCTP_V1_TRANSMITTER.code.length != 0,
            "expected Base CCTP V1 transmitter"
        );
        uint256 ownerKey = vm.envOr("PRIVATE_KEY", uint256(0));
        if (ownerKey == 0) ownerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        require(relay.owner() == vm.addr(ownerKey), "signer must own relay");
        bytes memory attestation = vm.envBytes("CCTP_ATTESTATION");
        require(attestation.length != 0, "missing attestation");

        vm.startBroadcast(ownerKey);
        relay.completeFundedCashOut(order.message, attestation, order.amount, order.params);
        vm.stopBroadcast();

        console.log("Check the relay receipt for CashOutDeposited or CashOutFailed.");
        console.log("CCTP delivery ID:", vm.toString(keccak256(order.message)));
    }
}

/// @notice Correct the legacy proxy that stored the Base TokenMessenger in the transmitter slot.
/// @dev Run separately after the layout-preserving upgrade and reconciliation. Existing messages
///      must be accounted for before this route can be used.
contract CorrectBaseCctpV1Transmitter is Script {
    function run() external {
        require(block.chainid == 8453, "Base only");
        require(vm.envBytes32("CASHOUT_RECONCILIATION_HASH") != bytes32(0), "reconciliation required");
        CashOutRelay relay = CashOutRelay(payable(vm.envAddress("RELAY_ADDRESS")));
        require(
            ICctpV1TokenMessenger(BASE_CCTP_V1_MESSENGER).localMessageTransmitter() == BASE_CCTP_V1_TRANSMITTER,
            "unexpected Circle transmitter"
        );
        vm.startBroadcast(relay.owner());
        relay.setCctpMessageTransmitter(BASE_CCTP_V1_MESSENGER, BASE_CCTP_V1_TRANSMITTER);
        vm.stopBroadcast();
        require(relay.cctpMessageTransmitter() == BASE_CCTP_V1_TRANSMITTER, "transmitter correction failed");
    }
}
