// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CashOutRelay} from "../../src/cashout/CashOutRelay.sol";
import {CashOutBridgeAdapter} from "../../src/cashout/CashOutBridgeAdapter.sol";

/// @dev Pause legacy requests and retries before taking a reconciliation snapshot. Match each
///      source request to its destination receipt or refund, including unrestricted CCTP
///      messages already redeemed to the proxy. CASHOUT_RECONCILIATION_HASH identifies the
///      reviewed inventory with no in-flight legacy deliveries. A balance check alone cannot
///      detect unredeemed source requests. Keep intake paused through upgrade and activation.
///      Unattributed USDC is quarantined on-chain at both steps. Match its original receipt or
///      bridge request before returning funds through resolveQuarantinedUsdc.
abstract contract CashOutUpgradeBase is Script {
    bytes32 private constant RELAY_STORAGE = 0x5e1d474c2191273291863dae5eebbfef4e74420e222e3e07d1ee3a5353725436;
    address private constant BASE_RELAY = 0xA65414A21dc114199cAfD7c6c3ed99488Eb9eFE5;

    bytes32 private constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    function _implementation(CashOutRelay relay) internal view returns (address) {
        return address(uint160(uint256(vm.load(address(relay), IMPLEMENTATION_SLOT))));
    }

    function _checkPredecessor(CashOutRelay relay) internal view {
        address expected = vm.envOr("CASHOUT_PREDECESSOR", address(0x495d73811Fbc4072A3ab46A2c271C1556501bEa4));
        bytes32 digest = vm.envOr(
            "CASHOUT_PREDECESSOR_HASH", bytes32(0x180a4f3691bc5e75aea4c1b125eede0af6ae426ff605b1a6b5a7cfa92b47dc90)
        );
        require(
            expected.code.length != 0 && _implementation(relay) == expected && expected.codehash == digest,
            "unexpected cash-out predecessor"
        );
    }

    struct Snapshot {
        address owner;
        address usdc;
        address escrow;
        address transmitter;
        address pendingOwner;
        address legacyExecutor;
        uint256 nonce;
        uint256 recoveries;
        uint256 surplus;
        bool sequential;
    }

    function relayOnBase() internal view returns (CashOutRelay) {
        require(block.chainid == 8453, "Base only");
        return CashOutRelay(payable(vm.envOr("RELAY_ADDRESS", BASE_RELAY)));
    }

    function snapshot(CashOutRelay relay) internal view returns (Snapshot memory state) {
        require(vm.envBytes32("CASHOUT_RECONCILIATION_HASH") != bytes32(0), "reconciliation required");
        return snapshotStorage(relay);
    }

    function snapshotStorage(CashOutRelay relay) internal view returns (Snapshot memory state) {
        state.owner = relay.owner();
        state.usdc = relay.usdc();
        state.escrow = relay.escrow();
        state.transmitter = relay.cctpMessageTransmitter();
        state.recoveries = relay.totalFailedAmount();
        require(
            state.owner != address(0) && state.usdc.code.length != 0 && state.escrow.code.length != 0
                && state.transmitter.code.length != 0,
            "invalid relay configuration"
        );
        require(state.recoveries == vm.envOr("CASHOUT_EXPECTED_RECOVERIES", uint256(0)), "review pending recoveries");
        uint256 balance = IERC20(state.usdc).balanceOf(address(relay));
        require(balance >= state.recoveries, "unbacked USDC recoveries");
        state.surplus = balance - state.recoveries;

        bytes32 namespacedEscrow = vm.load(address(relay), RELAY_STORAGE);
        if (namespacedEscrow == bytes32(0)) {
            require(
                vm.load(address(relay), bytes32(uint256(0))) == addressWord(state.escrow)
                    && vm.load(address(relay), bytes32(uint256(1))) == addressWord(state.usdc)
                    && vm.load(address(relay), bytes32(uint256(2))) == addressWord(state.owner)
                    && vm.load(address(relay), bytes32(uint256(3))) == addressWord(state.transmitter),
                "unknown sequential layout"
            );
            require(state.recoveries == 0, "recover legacy deposits first");
            state.sequential = true;
        } else {
            require(
                namespacedEscrow == addressWord(state.escrow)
                    && vm.load(address(relay), bytes32(uint256(RELAY_STORAGE) + 1)) == addressWord(state.usdc)
                    && vm.load(address(relay), bytes32(uint256(2))) == bytes32(0),
                "unknown namespaced layout"
            );
            // Earlier namespaced implementations did not expose the funded executor or use its slot.
            require(
                vm.load(address(relay), bytes32(uint256(RELAY_STORAGE) + 9)) == bytes32(0), "disable funded adapter"
            );
            state.pendingOwner = relay.pendingOwner();
            state.legacyExecutor = relay.bungeeExecutor();
            state.nonce = relay.depositNonce();
        }
    }

    function upgrade(CashOutRelay relay, Snapshot memory state, CashOutRelay implementation) internal {
        bytes memory setup = state.sequential
            ? abi.encodeCall(CashOutRelay.migrateToV2, ())
            : abi.encodeCall(CashOutRelay.checkUpgradeState, (state.recoveries));
        relay.upgradeToAndCall(address(implementation), setup);
        require(_implementation(relay) == address(implementation), "candidate not installed");
        require(
            relay.owner() == state.owner && relay.usdc() == state.usdc && relay.escrow() == state.escrow
                && relay.cctpMessageTransmitter() == state.transmitter && relay.totalFailedAmount() == state.recoveries
                && relay.quarantinedUsdc() >= state.surplus && relay.pendingOwner() == state.pendingOwner
                && relay.bungeeExecutor() == state.legacyExecutor && relay.depositNonce() == state.nonce
                && relay.fundedBridgeExecutor() == address(0),
            "upgrade state mismatch"
        );
        console.log("PASS: cash-out relay state preserved and adapter disabled");
    }

    function addressWord(address value) private pure returns (bytes32) {
        return bytes32(uint256(uint160(value)));
    }
}

contract UpgradeCashOutRelaySecurity is CashOutUpgradeBase {
    function run() external {
        CashOutRelay relay = relayOnBase();
        _checkPredecessor(relay);
        Snapshot memory state = snapshot(relay);
        vm.startBroadcast(state.owner);
        upgrade(relay, state, new CashOutRelay());
        vm.stopBroadcast();
    }
}

contract SimBase is CashOutUpgradeBase {
    function run() external {
        CashOutRelay relay = relayOnBase();
        _checkPredecessor(relay);
        Snapshot memory state = snapshot(relay);
        CashOutRelay implementation = new CashOutRelay();
        vm.prank(state.owner);
        upgrade(relay, state, implementation);
    }
}

/// @notice Exercise UUPS and storage preservation on a selected fork without making a claim
/// about off-chain bridge orders. The operational upgrade and adapter keep their inventory gates.
contract RehearseBaseRelayStorage is CashOutUpgradeBase {
    function run() external {
        vm.activeFork();
        CashOutRelay relay = relayOnBase();
        _checkPredecessor(relay);
        Snapshot memory state = snapshotStorage(relay);
        CashOutRelay implementation = new CashOutRelay();
        vm.prank(state.owner);
        upgrade(relay, state, implementation);
    }
}

/// @dev Provider evidence must cover the exact callback caller, selector, envelope encoding,
///      zero ETH forwarding, and approval of exactly the USDC delivery in the callback transaction.
///      CASHOUT_HISTORICAL_IDS is ABI-encoded bytes32[] from the reconciliation, including terminal
///      successes and cleared failures. Seed large histories with markLegacyDeliveriesProcessed
///      in owner batches before running this script.
abstract contract CashOutBridgeConfiguration is CashOutUpgradeBase {
    function configureReviewedAdapter(CashOutRelay relay, Snapshot memory state, bool forkOnly) internal {
        require(!state.sequential, "upgrade relay first");
        require(vm.envBytes32("CASHOUT_PROVIDER_VERIFICATION_HASH") != bytes32(0), "provider verification required");
        address executor = vm.envAddress("CASHOUT_BRIDGE_EXECUTOR");
        require(executor.codehash == vm.envBytes32("CASHOUT_EXECUTOR_CODE_HASH"), "executor code changed");
        address verifier = vm.envAddress("CASHOUT_BRIDGE_VERIFIER");
        bytes memory selector = vm.envBytes("CASHOUT_PROVIDER_CALLBACK_SELECTOR");
        require(
            selector.length == 4 && bytes4(selector) == CashOutBridgeAdapter.executeData.selector,
            "provider callback selector mismatch"
        );

        bytes32[] memory historicalIds = abi.decode(vm.envBytes("CASHOUT_HISTORICAL_IDS"), (bytes32[]));
        bool needsHistory;
        for (uint256 i; i < historicalIds.length; ++i) {
            if (!relay.isDeliveryProcessed(historicalIds[i])) needsHistory = true;
        }

        if (forkOnly) vm.startPrank(state.owner);
        else vm.startBroadcast(state.owner);
        if (needsHistory) relay.markLegacyDeliveriesProcessed(historicalIds);
        CashOutBridgeAdapter adapter = new CashOutBridgeAdapter(relay, executor, verifier);
        relay.activateFundedBridgeExecutor(address(adapter), state.recoveries);
        if (forkOnly) vm.stopPrank();
        else vm.stopBroadcast();

        require(
            relay.fundedBridgeExecutor() == address(adapter) && relay.quarantinedUsdc() >= state.surplus
                && address(adapter.relay()) == address(relay) && address(adapter.token()) == state.usdc
                && adapter.executor() == executor && adapter.verifier() == verifier,
            "adapter configuration mismatch"
        );
        console.log("PASS: cash-out adapter configured", address(adapter));
    }
}

contract ConfigureCashOutBridge is CashOutBridgeConfiguration {
    function run() external {
        CashOutRelay relay = relayOnBase();
        configureReviewedAdapter(relay, snapshot(relay), false);
    }
}
