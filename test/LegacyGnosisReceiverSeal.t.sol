// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {PoaManager} from "../src/PoaManager.sol";
import {PoaManagerSatellite} from "../src/crosschain/PoaManagerSatellite.sol";
import {DeterministicDeployer} from "../src/crosschain/DeterministicDeployer.sol";
import {LegacyGnosisReceiverSeal, LegacyGnosisSealAddress} from "../script/upgrades/LegacyGnosisReceiverSeal.sol";

contract LegacyGnosisReceiverSealTest is Test {
    using stdStorage for StdStorage;

    PoaManagerSatellite private constant LEGACY = PoaManagerSatellite(0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06);
    PoaManager private constant MANAGER = PoaManager(0x794fD39e75140ee1545B1B022E5486B7c863789b);
    DeterministicDeployer private constant FACTORY = DeterministicDeployer(0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a);
    address private constant MAILBOX = 0xaD09d78f4c6b9dA2Ae82b1D34107802d380Bb74f;
    PoaManagerSatellite private successor;
    LegacyGnosisReceiverSeal private seal;

    function setUp() public {
        vm.chainId(100);
        vm.etch(address(MANAGER), type(PoaManager).runtimeCode);
        stdstore.target(address(MANAGER)).sig("owner()").checked_write(address(LEGACY));
        // The deployed predecessor and current receiver share the Ownable2Step, pause and manager interfaces.
        PoaManagerSatellite sample = new PoaManagerSatellite(address(MANAGER), MAILBOX, 42161, makeAddr("old hub"));
        vm.etch(address(LEGACY), address(sample).code);
        stdstore.target(address(LEGACY)).sig("owner()").checked_write(address(this));
        vm.etch(address(FACTORY), type(DeterministicDeployer).runtimeCode);
        stdstore.target(address(FACTORY)).sig("owner()").checked_write(address(this));
        successor = new PoaManagerSatellite(address(MANAGER), MAILBOX, 42161, makeAddr("successor hub"));
        seal = LegacyGnosisReceiverSeal(
            FACTORY.deploy(
                LegacyGnosisSealAddress.salt(address(successor)), type(LegacyGnosisReceiverSeal).creationCode
            )
        );
        assertEq(address(seal), LegacyGnosisSealAddress.predict(address(successor)));
    }

    function testPermissionlessAcceptanceAfterAuthorizedDisconnection() public {
        LEGACY.transferOwnership(address(seal));
        LEGACY.setPaused(true);
        LEGACY.transferPoaManagerOwnership(address(successor));
        vm.deal(address(LEGACY), 1); // Forced dust carries no administrative authority.
        vm.prank(makeAddr("finalizer"));
        seal.seal();
        assertEq(LEGACY.owner(), address(seal));
        assertEq(LEGACY.pendingOwner(), address(0));
        assertTrue(LEGACY.paused());
        assertEq(MANAGER.owner(), address(successor));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        LEGACY.setPaused(false);
        (bool forwarded,) = address(seal).call(abi.encodeCall(LEGACY.setPaused, (false)));
        assertFalse(forwarded);
    }

    function testOnlyAcceptsWhilePausedAndNominatedOnGnosis() public {
        LEGACY.transferPoaManagerOwnership(address(successor));
        LEGACY.transferOwnership(address(seal));
        vm.expectRevert(LegacyGnosisReceiverSeal.ReceiverNotReady.selector);
        seal.seal();
        LEGACY.setPaused(true);
        vm.chainId(42161);
        vm.expectRevert(LegacyGnosisReceiverSeal.ReceiverNotReady.selector);
        seal.seal();
        vm.chainId(100);
        LEGACY.transferOwnership(makeAddr("different nominee"));
        vm.expectRevert(LegacyGnosisReceiverSeal.ReceiverNotReady.selector);
        seal.seal();
        assertEq(LEGACY.owner(), address(this));
    }

    function testRequiresTheExactNominatedSuccessorToOwnManager() public {
        LEGACY.transferOwnership(address(seal));
        LEGACY.setPaused(true);
        vm.expectRevert(LegacyGnosisReceiverSeal.WrongSuccessor.selector);
        seal.seal();
        PoaManagerSatellite alternative = new PoaManagerSatellite(address(MANAGER), MAILBOX, 42161, makeAddr("other"));
        LEGACY.transferPoaManagerOwnership(address(alternative));
        vm.expectRevert(LegacyGnosisReceiverSeal.WrongSuccessor.selector);
        seal.seal();
        assertEq(LEGACY.owner(), address(this));
    }
}
