// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {OrgRegistry} from "../../src/OrgRegistry.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {TaskManager} from "../../src/TaskManager.sol";
import {PaymentManager} from "../../src/PaymentManager.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {SecurityCandidateStaging} from "./StageSecurityCandidates.s.sol";

interface ITreasuryController {
    function owner() external view returns (address);
    function poaManager() external view returns (address);
    function upgradeBeaconDirect(string calldata kind, address implementation, string calldata version) external;
    function upgradeBeaconLocal(string calldata kind, address implementation, string calldata version) external;
}

/// @notice Arbitrum and Gnosis fork rehearsal for the installed TaskManager v9 and PaymentManager v4 roots.
/// Use disjoint [begin,end) organization ranges to keep fork RPC reads and gas bounded.
contract RehearseTreasuryUpgrade is SecurityCandidateStaging {
    struct Deployment {
        ITreasuryController controller;
        PoaManager manager;
        OrgRegistry orgs;
    }
    bytes32 constant TM = keccak256("TaskManager");
    bytes32 constant PM = keccak256("PaymentManager");
    bytes32 constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    uint256 constant PAYMENT_SLOT = uint256(keccak256("poa.paymentmanager.storage"));
    uint256 constant TASK_SLOT = uint256(keccak256("poa.taskmanager.storage"));

    struct Amount {
        bytes32 project;
        address asset;
        uint256 amount;
        uint256 gross;
        uint256 balance;
    }

    struct Snapshot {
        address proxy;
        address beacon;
        bytes32 history;
        uint256 count;
        Amount[] amounts;
        uint256 used;
        address excludedPin;
        uint256 nativeBalance;
        uint256 breadBalance;
    }

    function run(string calldata file, bytes32 digest, uint256 begin, uint256 end) external {
        _run(file, digest, begin, end, false);
    }

    /// @notice Include every organization and model the reviewed budget and allocation calls
    /// from its existing governor through its Executor, using only funds present on the fork.
    function runAll(string calldata file, bytes32 digest)
        external
        returns (uint256 projectCommitments, uint256 distributionDeficits, uint256 staticExceptions)
    {
        return _run(file, digest, 0, 0, true);
    }

    function _run(string calldata file, bytes32 digest, uint256 begin, uint256 end, bool modelAll)
        private
        returns (uint256 projectCommitments, uint256 distributionDeficits, uint256 staticExceptions)
    {
        vm.activeFork();
        Deployment memory d;
        bytes32 controllerHash;
        if (block.chainid == 100) {
            d.controller = ITreasuryController(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
            d.manager = PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b);
            d.orgs = OrgRegistry(0x3744b372abc41589226313F2bB1dB3aCAa22A854);
            controllerHash = 0xa462c5db7acab7582c495d67a7cfaabd43ba6a1de541a28aa24d82012e788756;
        } else if (block.chainid == 42161) {
            d.controller = ITreasuryController(0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71);
            d.manager = PoaManager(0xFF585Fae4A944cD173B19158C6FC5E08980b0815);
            d.orgs = OrgRegistry(0x7B023B9566b96616D54935AE8De80579c93f62aC);
            controllerHash = 0xea5c17ca5577e21f103b76d92752c5980768c4cec96b658757cb564e22e16319;
        } else {
            revert("Unsupported chain");
        }
        require(
            address(d.controller).codehash == controllerHash && d.controller.owner() == SIGNER
                && d.controller.poaManager() == address(d.manager) && d.manager.owner() == address(d.controller),
            "Wrong treasury deployment"
        );
        bytes32[] memory ids = d.orgs.getOrgIds();
        if (modelAll) end = ids.length;
        require(begin < end && end <= ids.length, "Invalid org range");
        Entry[] memory all = _plan(file, digest);
        (projectCommitments, staticExceptions) = _rehearse(d, all, ids, begin, end, TM, modelAll);
        uint256 excludedPayments;
        (distributionDeficits, excludedPayments) = _rehearse(d, all, ids, begin, end, PM, modelAll);
        staticExceptions += excludedPayments;
        console2.log("Static treasury exceptions", staticExceptions);
        console2.log("Organizations inspected", end - begin);
    }

    function _rehearse(
        Deployment memory d,
        Entry[] memory all,
        bytes32[] memory ids,
        uint256 begin,
        uint256 end,
        bytes32 kind,
        bool modelFunding
    ) private returns (uint256 findings, uint256 excluded) {
        Entry[] memory selected = new Entry[](1);
        for (uint256 i; i < all.length; ++i) {
            if (keccak256(bytes(all[i].name)) != kind) continue;
            require(selected[0].predicted == address(0) && all[i].isRegisteredType, "Duplicate treasury entry");
            selected[0] = all[i];
        }
        Entry memory e = selected[0];
        require(e.predicted != address(0), "Missing treasury entry");
        address beforeImpl = d.manager.getCurrentImplementationById(kind);
        bytes32 beforeHash = kind == TM
            ? bytes32(0x0bc39817bbb5ee4f39f8060a6aa505b4695698b2e2bc2a4517db8ffc7b223901)
            : bytes32(0x3b68a498f840f4041f41f14102009604aa19b52a23bb73a5a5f8a9af53c7c1c5);
        require(
            beforeImpl.codehash == beforeHash && d.manager.registry().getLatestImplementation(e.name) == beforeImpl,
            "Wrong installed treasury implementation"
        );
        Snapshot[] memory prior = new Snapshot[](end - begin);
        for (uint256 i = begin; i < end; ++i) {
            Snapshot memory s = _snapshot(d.orgs, ids[i], kind);
            if (s.proxy != address(0) && s.excludedPin == address(0)) {
                require(IBeacon(s.beacon).implementation() == beforeImpl, "Unexpected local predecessor");
            }
            prior[i - begin] = s;
        }
        vm.startPrank(SIGNER);
        _stage(selected);
        if (block.chainid == 42161) d.controller.upgradeBeaconLocal(e.name, e.predicted, e.version);
        else d.controller.upgradeBeaconDirect(e.name, e.predicted, e.version);
        vm.stopPrank();
        require(
            d.manager.getCurrentImplementationById(kind) == e.predicted
                && d.manager.registry().getImplementation(e.name, e.version) == e.predicted,
            "Root upgrade failed"
        );
        uint256 scanned;
        uint256 migratedProxies;
        for (uint256 i = begin; i < end; ++i) {
            Snapshot memory s = prior[i - begin];
            if (s.proxy == address(0)) continue;
            if (s.excludedPin != address(0)) {
                Snapshot memory pinned = _snapshot(d.orgs, ids[i], kind);
                require(
                    pinned.proxy == s.proxy && pinned.beacon == s.beacon && pinned.excludedPin == s.excludedPin
                        && pinned.breadBalance == s.breadBalance && pinned.nativeBalance == s.nativeBalance,
                    "Excluded local treasury changed"
                );
                ++excluded;
                console2.log(
                    string.concat(
                        "Excluded static treasury ",
                        e.name,
                        " ",
                        vm.toString(s.proxy),
                        " ",
                        vm.toString(s.beacon),
                        " ",
                        vm.toString(s.excludedPin),
                        " ",
                        vm.toString(s.nativeBalance),
                        " ",
                        vm.toString(s.breadBalance)
                    )
                );
                continue;
            }
            ++migratedProxies;
            require(IBeacon(s.beacon).implementation() == e.predicted, "Local pin does not follow root");
            if (kind == TM) {
                findings += s.used;
                _reconcileTasks(s, modelFunding);
            } else {
                findings += _reconcilePayments(s);
            }
            Snapshot memory after_ = _snapshot(d.orgs, ids[i], kind);
            require(
                after_.proxy == s.proxy && after_.beacon == s.beacon && after_.count == s.count
                    && after_.history == s.history,
                "Historical state changed"
            );
            scanned += s.count;
        }
        console2.log(string.concat(e.name, " migrated proxies"), migratedProxies);
        console2.log(e.name, scanned);
    }

    /// @dev The Decentral Park treasury pins at the December checkpoint contain code with an unknown
    /// layout. Read the physical routing and external balances only. Any other generation fails closed.
    function _knownStaticTreasury(OrgRegistry orgs, bytes32 org, bytes32 kind, Snapshot memory s)
        private
        view
        returns (bool)
    {
        if (block.chainid != 100 || org != 0x3721271eb827a52a5adf676136d302efe19c34e72f08e080b07b225eecf27d78) {
            return false;
        }
        bool task = kind == TM;
        address beacon = task ? 0x5abaa37Eae2cBF8317E6D7d630A097aE132ede3a : 0x2733dDcABf3d0879D8e8245De46dD84dFcD1161F;
        if (s.beacon != beacon) return false;
        SwitchableBeacon b = SwitchableBeacon(beacon);
        if (b.mode() != SwitchableBeacon.Mode.Static) return false;
        address proxy = task ? 0x2D9d397A842B8D691ea2A232062CbC8eF8eBbdB7 : 0xebC2224Dc7Ee7DdcE889e49685dB095780Be17a1;
        bytes32 proxyHash = task
            ? bytes32(0x21e843e7fa8ea01c0908dd435f4c163ffc8103da97d8fba4453858e071333b74)
            : bytes32(0xf6adb84fd811c59e302a99196125ca6f333a28465bf8369a1299719ffa7750bf);
        address root = task
            ? 0x8428e302052340F7Dd58151B7Af5F3a64c3C3b5B
            : address(bytes20(hex"720da342ddb2cee0dc288599dd3eaa76bd1d309b"));
        s.excludedPin = b.staticImplementation();
        require(
            s.proxy == proxy && s.proxy.codehash == proxyHash
                && beacon.codehash == 0x5d94f687975533770bcda08a0d85c785d0992d6d162d3595fc83908bb4c27a68
                && b.owner() == orgs.proxyOf(org, keccak256("Executor"))
                && b.owner() == address(bytes20(hex"2a01133997abe2a001862cf0b03b22fe958fa4bc"))
                && b.pendingOwner() == address(0) && b.mirrorBeacon() == root && b.implementation() == s.excludedPin
                && s.excludedPin == 0x5d9d1ce4e8efFa3aA2035De4855F025582EE9afa
                && s.excludedPin.codehash == 0x9cd159a81866714dd9dfced36dc3e8e933e4580ab953eb91055211c11e626bf4,
            "Unexpected independent treasury deployment"
        );
        s.nativeBalance = s.proxy.balance;
        s.breadBalance = IERC20(0xa555d5344f6FB6c65da19e403Cb4c1eC4a1a5Ee3).balanceOf(s.proxy);
        return true;
    }

    function _snapshot(OrgRegistry orgs, bytes32 org, bytes32 kind) private view returns (Snapshot memory s) {
        s.proxy = orgs.proxyOf(org, kind);
        if (s.proxy == address(0)) return s;
        s.beacon = address(uint160(uint256(vm.load(s.proxy, BEACON_SLOT))));
        require(s.beacon == orgs.getContractBeacon(keccak256(abi.encodePacked(org, kind))), "Beacon metadata mismatch");
        if (_knownStaticTreasury(orgs, org, kind, s)) return s;
        if (kind == TM) {
            // The TaskManager namespace packs nextTaskId in the low 48 bits of slot 5.
            s.count = uint48(uint256(vm.load(s.proxy, bytes32(TASK_SLOT + 5))));
            TaskManager manager = TaskManager(s.proxy);
            s.history = keccak256(abi.encode(manager.getLensData(4, ""), manager.getLensData(12, ""), s.proxy.balance));
            s.amounts = new Amount[](s.count);
            for (uint256 i; i < s.count; ++i) {
                bytes memory row = manager.getLensData(1, abi.encode(i));
                s.history = keccak256(abi.encode(s.history, row));
                (bytes32 project,,, uint96 bounty,, TaskManager.Status status, address asset) =
                    abi.decode(row, (bytes32, uint96, address, uint96, bool, TaskManager.Status, address));
                if (bounty == 0 || status == TaskManager.Status.COMPLETED || status == TaskManager.Status.CANCELLED) {
                    continue;
                }
                try manager.getLensData(2, abi.encode(project)) returns (bytes memory projectData) {
                    (,, bool exists) = abi.decode(projectData, (uint128, uint128, bool));
                    if (exists) _add(s, project, asset, bounty, bounty);
                } catch (bytes memory reason) {
                    require(bytes4(reason) == TaskManager.NotFound.selector, "Unexpected project read failure");
                }
            }
        } else {
            PaymentManager pay = PaymentManager(payable(s.proxy));
            s.count = pay.distributionCounter();
            s.history = keccak256(abi.encode(pay.owner(), pay.revenueShareToken(), s.proxy.balance));
            s.amounts = new Amount[](s.count);
            for (uint256 i = 1; i <= s.count; ++i) {
                (address asset, uint256 total, uint256 checkpoint, bytes32 merkle, uint256 claimed, bool finalized) =
                    pay.getDistribution(i);
                require(claimed <= total, "Claims exceed distribution");
                s.history = keccak256(abi.encode(s.history, asset, total, checkpoint, merkle, claimed, finalized));
                if (!finalized) _add(s, 0, asset, claimed, total);
            }
        }
        for (uint256 i; i < s.used; ++i) {
            s.history = keccak256(abi.encode(s.history, s.amounts[i]));
        }
    }

    function _add(Snapshot memory s, bytes32 project, address asset, uint256 amount, uint256 gross) private view {
        for (uint256 i; i < s.used; ++i) {
            if (s.amounts[i].project == project && s.amounts[i].asset == asset) {
                s.amounts[i].amount += amount;
                s.amounts[i].gross += gross;
                return;
            }
        }
        uint256 balance = asset == address(0) ? s.proxy.balance : IERC20(asset).balanceOf(s.proxy);
        s.amounts[s.used++] = Amount(project, asset, amount, gross, balance);
    }

    function _reconcileTasks(Snapshot memory s, bool modelFunding) private {
        TaskManager manager = TaskManager(s.proxy);
        for (uint256 offset; offset < s.count + 32; offset += 32) {
            manager.reconcileBountyReserves(32);
        }
        (, bool ready) = manager.bountyReserves(address(0));
        require(ready, "Unfinished bounty migration");
        uint256 snapshot;
        if (modelFunding && s.used != 0) snapshot = vm.snapshotState();
        bool[] memory modeled = new bool[](s.used);
        for (uint256 i; i < s.used; ++i) {
            Amount memory a = s.amounts[i];
            (uint256 allocated, uint256 committed,) = manager.projectBountyFunding(a.project, a.asset);
            require(allocated == 0 && committed == a.amount, "Wrong historical project reserve");
            uint256 total;
            for (uint256 j; j < s.used; ++j) {
                if (s.amounts[j].asset == a.asset) total += s.amounts[j].amount;
            }
            (uint256 reserved,) = manager.bountyReserves(a.asset);
            require(total == reserved, "Wrong aggregate bounty reserve");
            console2.log("Outstanding bounty asset", a.asset);
            console2.log("Project reserve awaiting governance allocation", committed);
            if (total > a.balance) console2.log("Token funding shortfall", total - a.balance);
            if (modelFunding) {
                modeled[i] = total <= a.balance && _modelAllocation(manager, a);
                console2.log(
                    string.concat(
                        "Project allocation ",
                        vm.toString(s.proxy),
                        " ",
                        vm.toString(uint256(a.project)),
                        " ",
                        vm.toString(a.asset),
                        " ",
                        vm.toString(committed),
                        " ",
                        vm.toString(total > a.balance ? total - a.balance : 0),
                        " ",
                        modeled[i] ? "modeled" : "pending"
                    )
                );
            }
        }
        if (modelFunding && s.used != 0) {
            _checkModeledFunding(manager, s, modeled, false);
            require(vm.revertToState(snapshot), "Could not restore allocation branch");
            _checkModeledFunding(manager, s, modeled, true);
        }
    }

    function _checkModeledFunding(TaskManager manager, Snapshot memory s, bool[] memory modeled, bool restored)
        private
        view
    {
        for (uint256 i; i < s.used; ++i) {
            Amount memory a = s.amounts[i];
            uint256 expectedAggregate;
            if (!restored) {
                for (uint256 j; j < s.used; ++j) {
                    if (modeled[j] && s.amounts[j].asset == a.asset) expectedAggregate += s.amounts[j].amount;
                }
            }
            (uint256 allocated, uint256 committed, uint256 aggregate) = manager.projectBountyFunding(a.project, a.asset);
            require(
                allocated == (modeled[i] && !restored ? a.amount : 0) && committed == a.amount
                    && aggregate == expectedAggregate,
                "Cumulative allocation mismatch"
            );
        }
    }

    function _modelAllocation(TaskManager manager, Amount memory a) private returns (bool) {
        Executor executor = Executor(payable(abi.decode(manager.getLensData(4, ""), (address))));
        if (address(executor).code.length == 0) return false;
        address governor = executor.allowedCaller();
        if (governor.code.length == 0 || executor.paused()) return false;
        (uint128 cap,) = abi.decode(manager.getLensData(9, abi.encode(a.project, a.asset)), (uint128, uint128));
        IExecutor.Call[] memory batch = new IExecutor.Call[](2);
        batch[0] = IExecutor.Call(
            address(manager),
            0,
            abi.encodeCall(
                manager.setConfig, (TaskManager.ConfigKey.BOUNTY_CAP, abi.encode(a.project, a.asset, uint256(cap)))
            )
        );
        batch[1] = IExecutor.Call(
            address(manager), 0, abi.encodeCall(manager.setProjectBountyFunding, (a.project, a.asset, a.amount))
        );
        vm.prank(governor);
        executor.execute(0, batch);
        return true;
    }

    function _reconcilePayments(Snapshot memory s) private returns (uint256 deficits) {
        PaymentManager pay = PaymentManager(payable(s.proxy));
        for (uint256 i = 1; i <= s.count; ++i) {
            pay.reconcileDistributionCommitment(i);
        }
        for (uint256 i = 1; i <= s.count; ++i) {
            pay.reconcileDistributionCommitment(i);
        }
        for (uint256 i; i < s.used; ++i) {
            Amount memory a = s.amounts[i];
            uint256 gross = uint256(vm.load(s.proxy, keccak256(abi.encode(a.asset, PAYMENT_SLOT + 4))));
            uint256 credits = uint256(vm.load(s.proxy, keccak256(abi.encode(a.asset, PAYMENT_SLOT + 5))));
            require(credits == a.amount && gross == a.gross, "Wrong recognized payment credits");
            console2.log("Outstanding distribution asset", a.asset);
            console2.log("Outstanding unclaimed amount", gross - credits);
            if (gross - credits > a.balance) {
                ++deficits;
                console2.log("Distribution backing shortfall", gross - credits - a.balance);
                console2.log(
                    string.concat(
                        "Distribution deficit ",
                        vm.toString(s.proxy),
                        " ",
                        vm.toString(a.asset),
                        " ",
                        vm.toString(gross - credits - a.balance)
                    )
                );
            }
        }
    }
}
