// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";
import {console2} from "forge-std/console2.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {PasskeyAccountFactory} from "../../src/PasskeyAccountFactory.sol";
import {PasskeyAccount} from "../../src/PasskeyAccount.sol";
import {UniversalAccountRegistry} from "../../src/UniversalAccountRegistry.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";

interface IWalletUpgradeController {
    function owner() external view returns (address);
    function poaManager() external view returns (PoaManager);
    function adminCall(address target, bytes calldata data) external returns (bytes memory);
    function upgradeBeaconLocal(string calldata name, address target, string calldata version) external;
    function upgradeBeaconDirect(string calldata name, address target, string calldata version) external;
}

/// @notice Exercise the original wallet beacon, account registry and existing wallets on an Arbitrum or Gnosis fork.
contract RehearseWalletBeacon is SecurityCandidateStaging {
    bytes32 constant WALLET = keccak256("PasskeyAccount");
    bytes32 constant REGISTRY = keccak256("ImplementationRegistry");
    bytes32 constant ACCOUNT_REGISTRY = keccak256("UniversalAccountRegistry");
    bytes32 constant EPOCH_FORMAT = keccak256("poa.recovery.epoch.v1");
    bytes32 constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);

    struct Deployment {
        IWalletUpgradeController controller;
        PoaManager core;
        UpgradeableBeacon beacon;
        PasskeyAccountFactory factory;
        UniversalAccountRegistry accounts;
    }

    function run(string calldata file, bytes32 digest, address[] calldata wallets)
        external
        returns (uint256 walletsChecked, uint256 adoptedEpoch, uint256 fallbackEpoch)
    {
        vm.activeFork();
        require(wallets.length > 0, "Missing factory wallet witnesses");
        Entry[] memory plan = _plan(file, digest);
        Entry memory primary = _entry(plan, WALLET);
        Entry memory fallbackImpl = _entry(plan, keccak256("PasskeyAccountRecoveryFallback"));
        Entry memory uar = _entry(plan, ACCOUNT_REGISTRY);
        Deployment memory d = _deployment();
        uint256 withoutCredential;
        uint256 withQuorum;
        bytes32[] memory state = new bytes32[](wallets.length);
        for (uint256 i; i < wallets.length; ++i) {
            require(i == 0 || wallets[i] > wallets[i - 1], "Use sorted distinct factory accounts");
            state[i] = _state(d, wallets[i]);
            PasskeyAccount wallet = PasskeyAccount(payable(wallets[i]));
            bytes32[] memory ids = wallet.getCredentialIds();
            bool active;
            for (uint256 j; j < ids.length; ++j) {
                if (wallet.getCredential(ids[j]).active) {
                    active = true;
                    break;
                }
            }
            if (!active) ++withoutCredential;
            uint256 threshold = wallet.recoveryThreshold();
            if (threshold != 0 && wallet.getGuardians().length >= threshold) ++withQuorum;
        }
        console2.log("Wallets without an active credential", withoutCredential);
        console2.log("Wallets with a configured guardian quorum", withQuorum);

        vm.startPrank(SIGNER);
        _stage(plan);
        PoaManager next = _walletManager(d);
        d.controller
            .adminCall(address(next), abi.encodeCall(next.approveRecoveryImplementation, (fallbackImpl.predicted)));
        _upgrade(d, uar);
        _upgrade(d, primary);
        require(d.accounts.passkeyFactory() == address(d.factory), "Registry factory changed");
        require(PasskeyAccount(payable(wallets[0])).recoveryPolicyVersion() == 0, "Unexpected predecessor epoch");
        d.controller.adminCall(address(d.beacon), abi.encodeCall(d.beacon.transferOwnership, (address(next))));
        d.controller
            .adminCall(
                address(next),
                abi.encodeCall(
                    next.adoptWalletBeacon, (d.beacon, primary.predicted, primary.runtimeHash, primary.version)
                )
            );

        adoptedEpoch = _verify(d, next, primary.predicted, wallets, state);
        // Exercise a separately registered rollback and both registry views on a disposable branch of the fork.
        uint256 checkpoint = vm.snapshotState();
        string memory rollbackVersion = fallbackImpl.version;
        d.controller
            .adminCall(
                address(next),
                abi.encodeCall(next.upgradeBeacon, ("PasskeyAccount", fallbackImpl.predicted, rollbackVersion))
            );
        d.controller
            .adminCall(
                address(d.core.registry()),
                abi.encodeCall(
                    ImplementationRegistry.registerImplementation,
                    ("PasskeyAccount", rollbackVersion, fallbackImpl.predicted, true)
                )
            );
        fallbackEpoch = _verify(d, next, fallbackImpl.predicted, wallets, state);
        require(fallbackEpoch > adoptedEpoch, "Rollback did not rotate epoch");
        require(vm.revertToState(checkpoint), "Fork checkpoint unavailable");
        vm.stopPrank();
        require(_verify(d, next, primary.predicted, wallets, state) == adoptedEpoch, "Restored rehearsal state differs");
        return (wallets.length, adoptedEpoch, fallbackEpoch);
    }

    function _deployment() private view returns (Deployment memory d) {
        if (block.chainid == 42161) {
            d.controller = IWalletUpgradeController(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71);
            d.core = PoaManager(0xFF585Fae4A944cD173B19158C6FC5E08980b0815);
            d.factory = PasskeyAccountFactory(0xbd3DE10FD95F398e8a02c98c4026d6f5661CdbE5);
            d.accounts = UniversalAccountRegistry(0x01A13c92321E9CA2C02577b92A4F8d2FDC4d8513);
        } else if (block.chainid == 100) {
            d.controller = IWalletUpgradeController(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
            d.core = PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b);
            d.factory = PasskeyAccountFactory(0x6B5E116688A0903a80d9eb9E0CbBDbd3aD3ce025);
            d.accounts = UniversalAccountRegistry(0x55F72CEB09cBC1fAAED734b6505b99b0a1DFA1cA);
        } else {
            revert("Unsupported chain");
        }

        require(
            d.controller.owner() == SIGNER && d.controller.poaManager() == d.core
                && d.core.owner() == address(d.controller),
            "Controller mismatch"
        );
        d.beacon = UpgradeableBeacon(d.core.getBeaconById(WALLET));
        require(
            d.beacon.owner() == address(d.core) && d.factory.poaManager() == address(d.core)
                && d.factory.accountBeacon() == address(d.beacon),
            "Factory beacon mismatch"
        );
        require(d.accounts.passkeyFactory() == address(d.factory), "Unexpected account registry factory");
        require(
            _beacon(address(d.factory)) == d.core.getBeaconById(keccak256("PasskeyAccountFactory"))
                && _beacon(address(d.accounts)) == d.core.getBeaconById(ACCOUNT_REGISTRY),
            "Proxy beacon mismatch"
        );
        bytes32 registryHash = block.chainid == 42161
            ? bytes32(0xe4f7ae8ef40fa1f47b0fb395ec8d2a28f7c779dfb4d07859ee36fb4586cb671d)
            : bytes32(0x1cb4ceac7c7f7184c5eeecc39588724b521038479d9bef61a2c36d35c927d2c3);
        require(
            d.beacon.implementation().codehash == 0x193da2932bc3bed4636ecbe57b74b6c81cbb02903db04c7c3cf64e5d49c013e7
                && d.core.getCurrentImplementationById(ACCOUNT_REGISTRY).codehash == registryHash,
            "Unreviewed predecessor"
        );
    }

    function _walletManager(Deployment memory d) private returns (PoaManager next) {
        // The installed registry remains owned by the shared core. Give the wallet portfolio its own writer
        // and an epoch-tracked registry beacon, initialized with the actual installed registry implementation.
        next = new PoaManager(address(0));
        require(
            next.owner() == SIGNER
                && address(next).codehash == 0xe8332878b422e1f3f0cb8fb40e93f7d71829fa5399b143688eb41174cdf17c0e,
            "Unreviewed wallet manager"
        );
        address impl = d.core.getCurrentImplementationById(REGISTRY);
        require(
            impl.codehash == 0x7b3f73210a5e36a58fc92decc22410c5cf0f558e4041965978ac19478b2f0ae2
                && impl == d.core.registry().getLatestImplementation("ImplementationRegistry")
                && _beacon(address(d.core.registry())) == d.core.getBeaconById(REGISTRY),
            "Implementation registry mismatch"
        );
        next.addContractType("ImplementationRegistry", impl);
        ImplementationRegistry walletRegistry = ImplementationRegistry(
            address(
                new BeaconProxy(
                    next.getBeaconById(REGISTRY), abi.encodeCall(ImplementationRegistry.initialize, (address(next)))
                )
            )
        );
        next.updateImplRegistry(address(walletRegistry));
        next.adminCall(
            address(walletRegistry),
            abi.encodeCall(ImplementationRegistry.registerImplementation, ("ImplementationRegistry", "v1", impl, true))
        );
        require(
            walletRegistry.getLatestImplementation("ImplementationRegistry") == impl,
            "Wallet registry bootstrap incomplete"
        );
        next.transferOwnership(address(d.core));
        require(
            next.owner() == address(d.core) && walletRegistry.owner() == address(next),
            "Wallet portfolio owner mismatch"
        );
    }

    function _verify(
        Deployment memory d,
        PoaManager next,
        address implementation,
        address[] calldata wallets,
        bytes32[] memory state
    ) private view returns (uint256 epoch) {
        (bytes32 format, uint256 value) = next.walletRecoveryEpoch(address(d.beacon));
        require(
            format == EPOCH_FORMAT && value > 0 && d.beacon.owner() == address(next)
                && next.getBeaconById(WALLET) == address(d.beacon) && d.beacon.implementation() == implementation
                && d.core.getCurrentImplementationById(WALLET) == implementation,
            "Canonical beacon mismatch"
        );
        require(
            next.owner() == address(d.core) && next.registry().owner() == address(next)
                && next.registry().getLatestImplementation("PasskeyAccount") == implementation
                && d.core.registry().getLatestImplementation("PasskeyAccount") == implementation,
            "Registry mismatch"
        );
        for (uint256 i; i < wallets.length; ++i) {
            PasskeyAccount wallet = PasskeyAccount(payable(wallets[i]));
            require(
                (wallet.recoveryPolicyVersion() >> 128) & type(uint120).max == value
                    && wallet.getPendingRecoveryIds().length == 0,
                "Wallet recovery policy mismatch"
            );
            require(_state(d, wallets[i]) == state[i], "Wallet history changed");
        }
        return value;
    }

    function _state(Deployment memory d, address account) private view returns (bytes32 h) {
        PasskeyAccount w = PasskeyAccount(payable(account));
        require(
            d.factory.isDeployedAccount(account) && w.factory() == address(d.factory)
                && _beacon(account) == address(d.beacon),
            "Unexpected factory account"
        );
        bytes32[] memory ids = w.getCredentialIds();
        uint48 delay = w.recoveryDelay();
        if (delay < 1 days) delay = 1 days;
        if (delay > 365 days) delay = 365 days;
        h = keccak256(abi.encode(account, ids, w.getGuardians(), w.recoveryThreshold(), delay));
        for (uint256 i; i < ids.length; ++i) {
            h = keccak256(abi.encode(h, w.getCredential(ids[i])));
        }
    }

    function _beacon(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, BEACON_SLOT))));
    }

    function _upgrade(Deployment memory d, Entry memory e) private {
        if (block.chainid == 42161) d.controller.upgradeBeaconLocal(e.name, e.predicted, e.version);
        else d.controller.upgradeBeaconDirect(e.name, e.predicted, e.version);
        require(
            d.core.getCurrentImplementationById(keccak256(bytes(e.name))) == e.predicted
                && d.core.registry().getImplementation(e.name, e.version) == e.predicted,
            "Core upgrade incomplete"
        );
    }

    function _entry(Entry[] memory all, bytes32 kind) private pure returns (Entry memory selected) {
        for (uint256 i; i < all.length; ++i) {
            if (keccak256(bytes(all[i].name)) == kind) {
                require(selected.predicted == address(0), "Duplicate candidate");
                selected = all[i];
            }
        }
        require(selected.predicted != address(0), "Missing candidate");
    }
}
