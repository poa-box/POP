// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {Bytes} from "@openzeppelin/contracts/utils/Bytes.sol";
import {IBeacon} from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import {Executor, IExecutor} from "../../src/Executor.sol";
import {DirectDemocracyVoting} from "../../src/DirectDemocracyVoting.sol";
import {HybridVoting} from "../../src/HybridVoting.sol";
import {IMembershipAuthority} from "../../src/interfaces/IMembershipAuthority.sol";
import {AccessV2Types} from "../../src/libs/AccessV2Types.sol";
import {AccessV2PermKeys} from "../../src/libs/AccessV2PermKeys.sol";
import {SwitchableBeacon} from "../../src/SwitchableBeacon.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {GnosisRecoveryTransaction} from "../helpers/GnosisRecoveryTransaction.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";

/// @notice Create individual 10-minute DCP recovery proposals through its installed Gnosis governor.
contract DecentralParkRecovery is Script {
    address public constant GOVERNOR = 0x1B80CA1EF7F274E141658A666fc12277957bF7A1;
    address public constant PROPOSER = 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9;
    address internal constant DCP_EXECUTOR = 0x2A01133997abE2a001862cf0B03B22fe958FA4bC;
    IMembershipAuthority internal constant DCP_AUTHORITY =
        IMembershipAuthority(0xFAa657f9efcd6E663D067a0D1E84567958201fe0);
    address internal constant INCIDENT_WALLET = 0xEB60269d22d0C406Ba605728aaC81C87fD81d2b3;
    HybridVoting private constant HV = HybridVoting(GOVERNOR);
    bytes32 private constant REMOVE = keccak256("remove");
    bytes32 private constant QUORUM = keccak256("quorum");
    bytes32 private constant RESTORE = keccak256("restore");
    bytes32 private constant PROPOSERS = keccak256("proposers");
    bytes32 private constant PROPOSERS_INPUT_HASH = 0x115715f64c0dcb2e1df4d0fea7d16167444f30e5e19a7cbd4795e90bef163d0d;
    uint256 private constant NEIGHBOR = 36180248838698575132261002770404529440178570924043841009651669962588160;
    uint256 private constant DELEGATE = 36180248838698575036480031466286475792781881727149517033480474826113024;
    uint256 private constant AGENT = 36180248838704852138215418147050311582205089393565619388924938860625920;
    uint256 private constant DCP_ROOT = 36180248427316158604443134246780344364021047815049448269641044954447872;
    uint256 private constant ENABLED = AccessV2PermKeys.EXISTS_BIT | 1;
    DirectDemocracyVoting private constant DIRECT = DirectDemocracyVoting(0xF3e3EB13214D9F98e6115e3C2602aE66340CD575);
    error ProposerPolicyChanged();
    string private constant CONFIG = "script/config/decentral-park-recovery.json";
    bytes32 private constant BEACON_SLOT = bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    uint32 private constant VOTING_MINUTES = 10;
    uint32 private constant PREVIOUS_VOTING_MINUTES = 4320;
    uint256 private constant CHECKPOINT = 49_722_550; // At this block proposals 0–13 predate the recovery plans.

    function createRemoval() external {
        _create("remove");
    }

    function createQuorum() external {
        _create("quorum");
    }

    /// @notice Remove both proposal-creation permissions from the DCP Neighbor role.
    function createProposerRestriction() external {
        _create("proposers");
    }

    function createRestoration() external {
        _create("restore");
    }

    function reviewedCalldata(string memory stage) public view returns (bytes memory raw) {
        bytes32 key = keccak256(bytes(stage));
        bytes32 digest;
        if (key == REMOVE) digest = 0x43f214e99698b9275b2dc83ec928bfea219f599fd15f894b89ba0b91b69ef4e6;
        else if (key == QUORUM) digest = 0xe9b49929756db46c3f8189e4559f05828e1acfbee33b7f76571fa1a0f9d8e034;
        else if (key == RESTORE) digest = 0x567681b066fd938593a29895b6e7c5f4490611de24e65656f3c255e1e2074f58;
        else if (key == PROPOSERS) digest = PROPOSERS_INPUT_HASH;
        else revert("Unknown recovery stage");
        raw = vm.parseJsonBytes(vm.readFile(CONFIG), string.concat(".", stage, ".transaction.data"));
        require(keccak256(raw) == digest, "Reviewed DCP proposal calldata changed");
    }

    /// @dev The operator wrapper has inspected every creation receipt through its pinned head.
    /// A foreign member can post identical calldata. Guard the wrapper's observed state rather
    /// than treating that member's proposal as one signed by the operator.
    function createReviewed(string memory stage, uint256 observedCount) external {
        _validateCustody();
        require(
            observedCount >= 14 && HV.proposalsCount() == observedCount, "DCP proposals changed since receipt review"
        );
        _create(stage);
    }

    function _create(string memory stage) internal {
        (bool found, uint256 existing) = findProposal(stage);
        if (found) {
            console2.log("Matching DCP proposal already exists", existing);
            return;
        }
        _submit(stage);
    }

    function _startRecoverySigner(address signer) internal virtual {
        ReleaseSigner.startBroadcast(vm, signer);
    }

    function _stopRecoverySigner() internal virtual {
        vm.stopBroadcast();
    }

    function _submit(string memory stage) internal {
        _checkStage(stage);
        require(
            DCP_AUTHORITY.hasPerm(PROPOSER, AccessV2PermKeys.HV_CREATE, bytes32(0)) != 0,
            "Proposer lost create permission"
        );
        bytes memory raw = reviewedCalldata(stage);
        uint256 next = HV.proposalsCount();
        _startRecoverySigner(PROPOSER);
        (bool ok, bytes memory reason) = GOVERNOR.call(raw);
        _stopRecoverySigner();
        if (!ok) assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        require(
            HV.proposalsCount() == next + 1
                && HV.proposalEndTimestamp(next) == block.timestamp + VOTING_MINUTES * 1 minutes,
            "DCP creation invariant"
        );
        require(!HV.pollRestricted(next) && HV.proposalQuorumOverride(next) == 0, "DCP ballot policy changed");
        console2.log("DCP proposal ID in simulation", next);
    }

    function _checkRecoveryWiring() internal view {
        require(block.chainid == 100 && block.number >= CHECKPOINT, "Requires reviewed Gnosis fork or chain");
        require(
            HV.executor() == DCP_EXECUTOR && HV.membershipAuthority() == address(DCP_AUTHORITY),
            "DCP governor custody changed"
        );
        require(
            Executor(payable(DCP_EXECUTOR)).allowedCaller() == GOVERNOR && DCP_AUTHORITY.executor() == DCP_EXECUTOR,
            "DCP execution path changed"
        );
        require(
            !HV.paused() && !DCP_AUTHORITY.paused() && !Executor(payable(DCP_EXECUTOR)).paused(), "DCP module paused"
        );
        require(HV.thresholdPct() == 50, "Review new DCP support threshold");
    }

    function _validateCustody() internal view {
        _checkRecoveryWiring();
        _requireDeployment(
            GOVERNOR, 0x4a6f9b969A78F51589ef60cD695323695D653651, 0x4c679183EF00d0a3DA41aEf789b320e687bdeA1A
        );
        _requireDeployment(
            DCP_EXECUTOR, 0x4bd2946C70F75C452Cc437625FC553dBfc57d9B4, 0xF731bC1019C7518077e490842b14400fA8Ff1791
        );
        _requireDeployment(
            address(DCP_AUTHORITY),
            0x8343D3200063fA8fF3d642c6B6d12DED37FcFD29,
            0x5976ffDE57db1c4CD694c674A8D57D99083079e4
        );
    }

    function _requireDeployment(address proxy, address beacon, address implementation) private view {
        require(
            address(uint160(uint256(vm.load(proxy, BEACON_SLOT)))) == beacon
                && IBeacon(beacon).implementation() == implementation,
            "DCP deployment changed"
        );
    }

    function _checkStage(string memory stage) internal view {
        bytes32 key = keccak256(bytes(stage));
        if (key == REMOVE) {
            require(DCP_AUTHORITY.subjectCount() == 4, "Review changed DCP roles");
            require(!_removed(), "DCP removal already applied");
        } else if (key == QUORUM) {
            require(HV.quorum() == 0, "Review current DCP quorum");
        } else if (key == PROPOSERS) {
            _checkProposerPolicy(false);
        } else {
            require(key == RESTORE, "Unknown recovery stage");
            _checkExistingRestorationVote();
            _checkProposerPolicy(true);
        }
    }

    function _checkResult(string memory stage) internal view {
        bytes32 key = keccak256(bytes(stage));
        if (key == REMOVE) {
            require(_removed(), "DCP removal unverified");
        } else if (key == QUORUM) {
            require(HV.quorum() == 2, "DCP quorum unverified");
        } else if (key == PROPOSERS) {
            _checkProposerPolicy(true);
        } else {
            require(key == RESTORE && _removed() && HV.quorum() == 2, "DCP recovery state changed");
            _checkTreasuries(true);
        }
    }

    /// @dev An earlier authentic restoration ballot keeps its voting period. Restoration execution
    /// always uses _checkStage and additionally requires the new proposer limits.
    function _checkExistingRestorationVote() internal view {
        require(HV.quorum() == 2 && _removed(), "Execute DCP removal and quorum first");
        _checkTreasuries(false);
    }

    function _checkProposerPolicy(bool restricted) private view {
        _requireDeployment(
            address(DIRECT), 0x3D0D02d19F90a7a6C3D5cD4cdA69e32cdDA5531D, 0x9c8985294EE32455D7B6C41381dA40431039F011
        );
        _checkProposerPermissions(restricted);
    }

    function _checkProposerPermissions(bool restricted) internal view {
        if (DIRECT.executor() != DCP_EXECUTOR || DIRECT.membershipAuthority() != address(DCP_AUTHORITY)) {
            revert ProposerPolicyChanged();
        }
        _checkPermissionRows(AccessV2PermKeys.HV_CREATE, !restricted, true);
        _checkPermissionRows(AccessV2PermKeys.DD_CREATE, !restricted, false);
        _checkPermissionRows(AccessV2PermKeys.DD_VOTE, true, false);
        _checkClosedRole(DELEGATE);
        _checkClosedRole(AGENT);
        if (
            !DCP_AUTHORITY.isMember(DELEGATE, PROPOSER)
                || DCP_AUTHORITY.hasPerm(PROPOSER, AccessV2PermKeys.HV_CREATE, bytes32(0)) == 0
                || DCP_AUTHORITY.hasPerm(PROPOSER, AccessV2PermKeys.DD_CREATE, bytes32(0)) == 0
        ) revert ProposerPolicyChanged();
    }

    function _checkPermissionRows(bytes32 key, bool neighbor, bool agent) private view {
        uint256[] memory holders = DCP_AUTHORITY.subjectsWithKey(key, bytes32(0));
        if (
            holders.length != 1 + (neighbor ? 1 : 0) + (agent ? 1 : 0)
                || DCP_AUTHORITY.getPerm(NEIGHBOR, key, bytes32(0)) != (neighbor ? ENABLED : 0)
                || DCP_AUTHORITY.getPerm(DELEGATE, key, bytes32(0)) != ENABLED
                || DCP_AUTHORITY.getPerm(AGENT, key, bytes32(0)) != (agent ? ENABLED : 0)
        ) revert ProposerPolicyChanged();
        // The installed authority folds enumerated rows. Check the index as well as the stored words.
        bool sawNeighbor;
        bool sawDelegate;
        bool sawAgent;
        for (uint256 i; i < holders.length; ++i) {
            if (holders[i] == NEIGHBOR) sawNeighbor = true;
            else if (holders[i] == DELEGATE) sawDelegate = true;
            else if (holders[i] == AGENT) sawAgent = true;
            else revert ProposerPolicyChanged();
        }
        if (sawNeighbor != neighbor || !sawDelegate || sawAgent != agent) revert ProposerPolicyChanged();
    }

    function _checkClosedRole(uint256 subject) private view {
        // The installed authority has no subjectDefaultAllow getter. Its SubjectRec at mapping +9
        // starts with one byte each for exists, kind (0 = role) and defaultAllow.
        bytes32 slot = keccak256(abi.encode(subject, uint256(keccak256("poa.membershipauthority.storage")) + 9));
        if (uint24(uint256(vm.load(address(DCP_AUTHORITY), slot))) != 1) revert ProposerPolicyChanged();
        (uint32 quorum, uint256 vouchers,) = DCP_AUTHORITY.vouchConfig(subject);
        IMembershipAuthority.ManagerConfig memory manager = DCP_AUTHORITY.getManagerConfig(subject);
        if ((quorum != 0 && vouchers != DELEGATE) || (manager.caps != 0 && manager.managerSubject != DELEGATE)) {
            revert ProposerPolicyChanged();
        }
    }

    function _removed() private view returns (bool) {
        if (
            DCP_AUTHORITY.userSubjects(INCIDENT_WALLET).length != 0
                || DCP_AUTHORITY.hasPerm(INCIDENT_WALLET, AccessV2PermKeys.HV_CREATE, bytes32(0)) != 0
        ) return false;
        uint256[4] memory subjects = [NEIGHBOR, DELEGATE, AGENT, DCP_ROOT];
        for (uint256 i; i < subjects.length; ++i) {
            (bool present, AccessV2Types.RuleKind kind, AccessV2Types.RuleAuthor author, bool delegable) =
                DCP_AUTHORITY.getRuleFlags(subjects[i], INCIDENT_WALLET);
            if (
                !present || kind != AccessV2Types.RuleKind.Ban || author != AccessV2Types.RuleAuthor.Governance
                    || delegable
            ) return false;
        }
        return true;
    }

    function _checkTreasuries(bool restored) private view {
        _checkTreasury(
            "TaskManager",
            0x2D9d397A842B8D691ea2A232062CbC8eF8eBbdB7,
            0x5abaa37Eae2cBF8317E6D7d630A097aE132ede3a,
            0x8428e302052340F7Dd58151B7Af5F3a64c3C3b5B,
            restored
        );
        _checkTreasury(
            "PaymentManager",
            0xebC2224Dc7Ee7DdcE889e49685dB095780Be17a1,
            0x2733dDcABf3d0879D8e8245De46dD84dFcD1161F,
            0x720Da342dDB2cEE0dC288599dD3eAa76BD1D309B,
            restored
        );
    }

    function _checkTreasury(string memory name, address proxy, address localBeacon, address root, bool restored)
        private
        view
    {
        SwitchableBeacon local = SwitchableBeacon(localBeacon);
        require(local.owner() == DCP_EXECUTOR && local.mirrorBeacon() == root, "Treasury custody changed");
        require(
            PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b).getBeaconById(keccak256(bytes(name))) == root,
            "Poa root changed"
        );
        address latest = IBeacon(root).implementation();
        require(
            latest.code.length != 0
                && ImplementationRegistry(0x72c16812aE2a6819F4d0D9E432A3818712fa5c63).getLatestImplementation(name)
                    == latest,
            "Treasury root differs from registry"
        );
        require(
            local.mode() == (restored ? SwitchableBeacon.Mode.Mirror : SwitchableBeacon.Mode.Static),
            "Review current DCP treasury mode"
        );
        _requireDeployment(proxy, localBeacon, restored ? latest : 0x5d9d1ce4e8efFa3aA2035De4855F025582EE9afa);
    }

    error UnexpectedDCPHistory();
    error DuplicateRecoveryProposal();

    struct Discovery {
        bool found;
        uint256 id;
        uint256 creationBlock;
        bool[] seen;
        uint256 seenCount;
    }

    /// @notice Locate the reviewed proposal by its originating transaction and stored ballot.
    function findProposal(string memory stage) public returns (bool found, uint256 id) {
        (found, id,) = _findReviewed(stage);
    }

    function _findReviewed(string memory stage) internal returns (bool, uint256, uint256) {
        _validateCustody();
        return _findReviewedHistory(stage);
    }

    function _findReviewedHistory(string memory stage) internal returns (bool, uint256, uint256) {
        bytes memory raw = reviewedCalldata(stage);
        uint256 total = HV.proposalsCount();
        if (total < 14) revert UnexpectedDCPHistory();
        if (total == 14) return (false, 0, 0);
        Discovery memory result;
        result.seen = new bool[](total - 14);
        bytes32[] memory topics = new bytes32[](1);
        for (uint256 first = CHECKPOINT + 1; first <= block.number; first += 5000) {
            uint256 last = first + 4999 < block.number ? first + 4999 : block.number;
            topics[0] = keccak256("NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)");
            _scan(vm.eth_getLogs(first, last, GOVERNOR, topics), result, raw, true);
            topics[0] = keccak256("NewHatProposal(uint256,bytes,bytes32,uint8,uint64,uint64,uint256[])");
            _scan(vm.eth_getLogs(first, last, GOVERNOR, topics), result, raw, false);
        }
        if (result.seenCount != result.seen.length) revert UnexpectedDCPHistory();
        return (result.found, result.id, result.creationBlock);
    }

    function _scan(Vm.EthGetLogs[] memory entries, Discovery memory result, bytes memory raw, bool unrestricted)
        private
    {
        for (uint256 i; i < entries.length; ++i) {
            Vm.EthGetLogs memory entry = entries[i];
            if (entry.removed) continue;
            uint256 id = abi.decode(entry.data, (uint256));
            if (id < 14 || id - 14 >= result.seen.length || result.seen[id - 14]) revert UnexpectedDCPHistory();
            result.seen[id - 14] = true;
            ++result.seenCount;
            if (!unrestricted || !_matchRecord(entry, raw)) continue;
            if (result.found) revert DuplicateRecoveryProposal();
            result.found = true;
            result.id = id;
            result.creationBlock = entry.blockNumber;
        }
    }

    /// @notice Authenticate the original transaction and ballot at an operator-supplied creation height.
    function matchesProposalAt(string memory stage, uint256 id, uint256 creationBlock) public returns (bool) {
        _validateCustody();
        if (creationBlock <= CHECKPOINT || creationBlock > block.number) revert UnexpectedDCPHistory();
        bytes memory raw = reviewedCalldata(stage);
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)");
        Vm.EthGetLogs[] memory entries = vm.eth_getLogs(creationBlock, creationBlock, GOVERNOR, topics);
        for (uint256 i; i < entries.length; ++i) {
            Vm.EthGetLogs memory entry = entries[i];
            if (!entry.removed && abi.decode(entry.data, (uint256)) == id && _matchRecord(entry, raw)) return true;
        }
        return false;
    }

    function _matchRecord(Vm.EthGetLogs memory entry, bytes memory raw) private returns (bool) {
        bytes32 digest = _reviewedInputHash(raw, entry.data);
        return digest != bytes32(0) && GnosisRecoveryTransaction.matches(vm, entry, PROPOSER, GOVERNOR, digest);
    }

    /// @dev Continue to operate an existing, authenticated 72-hour ballot at its original deadline.
    /// Both durations must commit to the same title, description, electorate and action batches.
    function _reviewedInputHash(bytes memory raw, bytes memory eventData) private view returns (bytes32) {
        (
            bytes memory title,
            bytes32 description,,
            uint8 options,
            IExecutor.Call[][] memory batches,
            uint256[] memory hats
        ) = abi.decode(Bytes.slice(raw, 4), (bytes, bytes32, uint32, uint8, IExecutor.Call[][], uint256[]));
        (
            uint256 id,
            bytes memory eventTitle,
            bytes32 eventDescription,
            uint8 eventOptions,
            uint64 end,
            uint64 created
        ) = abi.decode(eventData, (uint256, bytes, bytes32, uint8, uint64, uint64));
        if (keccak256(eventTitle) != keccak256(title) || description != eventDescription || options != eventOptions) {
            return bytes32(0);
        }
        uint32 duration;
        if (end == created + VOTING_MINUTES * 1 minutes) {
            duration = VOTING_MINUTES;
        } else if (end == created + PREVIOUS_VOTING_MINUTES * 1 minutes && keccak256(raw) != PROPOSERS_INPUT_HASH) {
            duration = PREVIOUS_VOTING_MINUTES;
        } else {
            return bytes32(0);
        }
        if (
            HV.proposalCreatedAt(id) != created || HV.proposalEndTimestamp(id) != end || HV.pollRestricted(id)
                || HV.proposalQuorumOverride(id) != 0 || !_matchBatches(id, batches)
        ) return bytes32(0);
        return
            keccak256(
                abi.encodeCall(HybridVoting.createProposal, (title, description, duration, options, batches, hats))
            );
    }

    /// @dev The reviewed v14 governor exposes no action getter. Its Proposal stride is ten words and batches is field +4.
    function _matchBatches(uint256 id, IExecutor.Call[][] memory batches) private view returns (bool) {
        uint256 arraySlot = uint256(keccak256("poa.hybridvoting.v2.storage")) + 6;
        uint256 batchSlot = uint256(keccak256(abi.encode(arraySlot))) + 10 * id + 4;
        if (uint256(vm.load(GOVERNOR, bytes32(batchSlot))) != batches.length) return false;
        uint256 optionBase = uint256(keccak256(abi.encode(batchSlot)));
        for (uint256 i; i < batches.length; ++i) {
            if (uint256(vm.load(GOVERNOR, bytes32(optionBase + i))) != batches[i].length) return false;
            uint256 callBase = uint256(keccak256(abi.encode(optionBase + i)));
            for (uint256 j; j < batches[i].length; ++j) {
                IExecutor.Call memory action = batches[i][j];
                uint256 slot = callBase + 3 * j;
                if (
                    address(uint160(uint256(vm.load(GOVERNOR, bytes32(slot))))) != action.target
                        || uint256(vm.load(GOVERNOR, bytes32(slot + 1))) != action.value
                        || !_matchActionData(slot + 2, action.data)
                ) return false;
            }
        }
        return true;
    }

    function _matchActionData(uint256 slot, bytes memory data) private view returns (bool) {
        // All reviewed actions use Solidity's long-bytes representation (at least 32 bytes).
        if (data.length < 32 || uint256(vm.load(GOVERNOR, bytes32(slot))) != data.length * 2 + 1) return false;
        uint256 words = (data.length + 31) / 32;
        uint256 base = uint256(keccak256(abi.encode(slot)));
        for (uint256 i; i < words; ++i) {
            bytes32 expected;
            assembly ("memory-safe") { expected := mload(add(add(data, 32), mul(i, 32))) }
            if (vm.load(GOVERNOR, bytes32(base + i)) != expected) return false;
        }
        return true;
    }
}
