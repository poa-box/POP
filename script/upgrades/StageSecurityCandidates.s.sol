// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {ReleaseSigner} from "../helpers/ReleaseSigner.sol";
import {PoaManager} from "../../src/PoaManager.sol";
import {ImplementationRegistry} from "../../src/ImplementationRegistry.sol";
import {DeterministicDeployer} from "../../src/crosschain/DeterministicDeployer.sol";

/// @dev Stages reviewed CREATE3 candidates and their linked libraries without changing any live registry, beacon or proxy.
abstract contract SecurityCandidateStaging is Script {
    error InvalidPlan();
    error InvalidDeployment(address target);
    error OccupiedVersion(string kind, string version);

    DeterministicDeployer internal constant DD = DeterministicDeployer(0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);
    address internal constant SIGNER = 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9;

    // Foundry decodes JSON object fields alphabetically.
    struct Entry {
        bytes creationCode;
        bool isRegisteredType;
        string name;
        address predicted;
        bytes32 runtimeHash;
        string version;
    }

    function _plan(string memory file, bytes32 digest) internal view returns (Entry[] memory entries) {
        string memory json = vm.readFile(file);
        if (sha256(bytes(json)) != digest) revert InvalidPlan();
        entries = abi.decode(vm.parseJson(json, ".entries"), (Entry[]));
        if (entries.length == 0) revert InvalidPlan();
        address registry;
        address manager;
        if (block.chainid == 100) {
            registry = 0x72c16812aE2a6819F4d0D9E432A3818712fa5c63;
            manager = 0x794fD39e75140ee1545B1B022E5486B7c863789b;
        } else if (block.chainid == 42161) {
            registry = 0x5e5F4269ef727FFDE6A62509C27A7C6c0D39dBB9;
            manager = 0xFF585Fae4A944cD173B19158C6FC5E08980b0815;
        } else {
            revert InvalidDeployment(address(0));
        }
        if (address(DD).codehash != keccak256(type(DeterministicDeployer).runtimeCode) || DD.owner() != SIGNER) {
            revert InvalidDeployment(address(DD));
        }
        if (address(PoaManager(manager).registry()) != registry || ImplementationRegistry(registry).owner() != manager)
        {
            revert InvalidDeployment(registry);
        }
        for (uint256 i; i < entries.length; ++i) {
            Entry memory e = entries[i];
            if (
                bytes(e.name).length == 0 || bytes(e.version).length == 0 || e.creationCode.length == 0
                    || e.predicted != DD.computeAddress(DD.computeSalt(e.name, e.version))
            ) revert InvalidPlan();
            if (e.predicted.code.length != 0 && e.predicted.codehash != e.runtimeHash) {
                revert InvalidDeployment(e.predicted);
            }
            // Any public name/version can collide, including a library or factory.
            (bool ok, bytes memory data) =
                registry.staticcall(abi.encodeCall(ImplementationRegistry.getImplementation, (e.name, e.version)));
            if (ok) {
                if (abi.decode(data, (address)) != e.predicted || e.predicted.code.length == 0) {
                    revert OccupiedVersion(e.name, e.version);
                }
            } else if (data.length != 4 || bytes4(data) != ImplementationRegistry.VersionUnknown.selector) {
                revert InvalidDeployment(registry);
            }
        }
    }

    function _stage(Entry[] memory entries) internal {
        for (uint256 i; i < entries.length; ++i) {
            Entry memory e = entries[i];
            if (e.predicted.code.length == 0) {
                if (DD.deploy(DD.computeSalt(e.name, e.version), e.creationCode) != e.predicted) {
                    revert InvalidDeployment(e.predicted);
                }
            }
            if (e.predicted.codehash != e.runtimeHash) revert InvalidDeployment(e.predicted);
        }
    }

    function _simulateStaging(Entry[] memory entries) internal returns (uint256) {
        vm.activeFork();
        vm.startPrank(SIGNER);
        _stage(entries);
        vm.stopPrank();
        return entries.length;
    }

    function _recordStaging(Entry[] memory entries) internal {
        ReleaseSigner.startBroadcast(vm, SIGNER);
        _stage(entries);
        vm.stopBroadcast();
    }
}

contract SimSecurityCandidateStaging is SecurityCandidateStaging {
    function run(string calldata file, bytes32 digest) external returns (uint256) {
        return _simulateStaging(_plan(file, digest));
    }
}

contract StageSecurityCandidates is SecurityCandidateStaging {
    function run(string calldata file, bytes32 digest) external {
        _recordStaging(_plan(file, digest));
    }
}

contract VerifySecurityCandidateStaging is SecurityCandidateStaging {
    function run(string calldata file, bytes32 digest) external view {
        Entry[] memory entries = _plan(file, digest);
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].predicted.code.length == 0 || entries[i].predicted.codehash != entries[i].runtimeHash) {
                revert InvalidDeployment(entries[i].predicted);
            }
        }
    }
}
