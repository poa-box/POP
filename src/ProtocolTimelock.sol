// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.20;

import {RemoteCommand} from "./crosschain/RemoteCommand.sol";
import {PoaManagerHub} from "./crosschain/PoaManagerHub.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

address constant POA_ARBITRUM_EXECUTOR = 0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41;

/// @notice Target-side controller for a protocol that delegates changes to a Poa organization.
/// The proposer schedules the exact calls, an independent guardian may cancel, and anyone may
/// execute a mature operation during the grace period. The delay is fixed for this controller.
contract ProtocolTimelock is TimelockController {
    address public immutable governanceProposer;
    address public immutable governanceGuardian;
    uint256 public constant MINIMUM_DELAY = 2 days;
    uint256 public constant EXECUTION_WINDOW = 7 days;
    error InvalidPolicy();
    error ExpiredOperation();
    error UnexpectedReturn();

    struct CheckedCall {
        address target;
        bytes32 runtimeHash;
        bytes data;
        bytes32 returnHash;
        RemoteCommand.StateCheck[] beforeChecks;
        RemoteCommand.StateCheck[] afterChecks;
    }

    constructor(address proposer, address canceller, uint256 delay)
        TimelockController(delay, _singleton(proposer), _singleton(address(0)), address(0))
    {
        if (
            proposer == address(0) || canceller == address(0) || (proposer == canceller && !_allowsSharedGuardian())
                || delay < MINIMUM_DELAY
        ) {
            revert InvalidPolicy();
        }
        governanceProposer = proposer;
        governanceGuardian = canceller;
        _grantRole(CANCELLER_ROLE, canceller);
    }

    /// @dev Constructor-only policy. Generic protocol handoffs require an independent guardian.
    function _allowsSharedGuardian() internal pure virtual returns (bool) {
        return false;
    }

    function _singleton(address account) private pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }

    /// @dev Authorization is constrained by identities embedded in runtime bytecode, even if
    /// unexpected membership entries exist in storage. A revoked privilege stays revoked.
    function hasRole(bytes32 role, address account) public view override returns (bool) {
        bool allowed = (role == PROPOSER_ROLE && account == governanceProposer)
            || (role == CANCELLER_ROLE && (account == governanceGuardian || account == governanceProposer))
            || (role == EXECUTOR_ROLE && account == address(0))
            || (role == DEFAULT_ADMIN_ROLE && account == address(this));
        return allowed && super.hasRole(role, account);
    }

    /// @dev Role grants are constructor-only. To change who governs the target, govern a
    /// handoff to a new controller. Revocation remains available through the delayed self-call path.
    function grantRole(bytes32, address) public pure override {
        revert InvalidPolicy();
    }

    /// @notice Checked write, callable only by the controller while executing its own schedule.
    function callChecked(CheckedCall calldata call_) external payable {
        if (
            msg.sender != address(this) || call_.data.length < 4 || call_.beforeChecks.length == 0
                || call_.afterChecks.length == 0
        ) revert InvalidPolicy();
        RemoteCommand.checkCode(call_.target, call_.runtimeHash);
        RemoteCommand.checkState(call_.beforeChecks);
        bytes memory result = RemoteCommand.callBounded(call_.target, msg.value, call_.data);
        if (
            keccak256(result) != call_.returnHash
                || (result.length == 32 && abi.decode(result, (bytes32)) == bytes32(0))
        ) {
            revert UnexpectedReturn();
        }
        RemoteCommand.checkState(call_.afterChecks);
    }

    function _execute(address target, uint256 value, bytes calldata data) internal override {
        if (data.length == 0) {
            // Empty calldata may transfer native currency to an existing account or a smart wallet.
            if (value == 0 || target == address(0)) revert InvalidPolicy();
            RemoteCommand.callBounded(target, value, data);
            return;
        } else if (target != address(this) || bytes4(data) != this.callChecked.selector) {
            revert InvalidPolicy();
        }
        RemoteCommand.callBounded(target, value, data);
    }

    function schedule(
        address target,
        uint256 value,
        bytes calldata payload,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) public override {
        _checkSchedule(target, payload, delay);
        super.schedule(target, value, payload, predecessor, salt, delay);
    }

    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) public override {
        if (targets.length != payloads.length) revert InvalidPolicy();
        for (uint256 i; i < targets.length; ++i) {
            _checkSchedule(targets[i], payloads[i], delay);
        }
        super.scheduleBatch(targets, values, payloads, predecessor, salt, delay);
    }

    function _checkSchedule(address target, bytes calldata payload, uint256 delay) private view {
        if (payload.length == 0) return;
        if (target != address(this) || bytes4(payload) != this.callChecked.selector) revert InvalidPolicy();
        CheckedCall memory action = abi.decode(payload[4:], (CheckedCall));
        uint64 deadline = this.remoteDeadline(action.data);
        if (deadline != 0 && deadline < block.timestamp + delay + RemoteCommand.DELIVERY_MARGIN) {
            revert ExpiredOperation();
        }
    }

    function remoteDeadline(bytes calldata data) external pure returns (uint64) {
        if (bytes4(data) == PoaManagerHub.executeReviewed.selector) {
            return abi.decode(data[4:], (RemoteCommand.Release)).validUntil;
        }
        if (bytes4(data) == PoaManagerHub.dispatchReviewed.selector) {
            (, uint64 deadline) = abi.decode(data[4:], (RemoteCommand.Destination, uint64));
            return deadline;
        }
        return 0;
    }

    function updateDelay(uint256) external pure override {
        revert InvalidPolicy();
    }

    function execute(address target, uint256 value, bytes calldata data, bytes32 predecessor, bytes32 salt)
        public
        payable
        override
    {
        _checkExpiry(hashOperation(target, value, data, predecessor, salt));
        super.execute(target, value, data, predecessor, salt);
    }

    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata data,
        bytes32 predecessor,
        bytes32 salt
    ) public payable override {
        _checkExpiry(hashOperationBatch(targets, values, data, predecessor, salt));
        super.executeBatch(targets, values, data, predecessor, salt);
    }

    function _checkExpiry(bytes32 operation) private view {
        uint256 readyAt = getTimestamp(operation);
        if (readyAt > 1 && block.timestamp > readyAt && block.timestamp - readyAt > EXECUTION_WINDOW) {
            revert ExpiredOperation();
        }
    }
}

/// @notice Arbitrum home Hub controller. Poa's Executor alone may schedule or cancel a release.
contract PoaArbitrumHubTimelock is ProtocolTimelock {
    constructor(uint256 delay) ProtocolTimelock(POA_ARBITRUM_EXECUTOR, POA_ARBITRUM_EXECUTOR, delay) {
        if (block.chainid != 42161 || POA_ARBITRUM_EXECUTOR.code.length == 0) revert InvalidPolicy();
    }

    function _allowsSharedGuardian() internal pure override returns (bool) {
        return true;
    }
}
