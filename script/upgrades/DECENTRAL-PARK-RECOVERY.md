# Decentral Park recovery on Gnosis

**Completed December 10, 2026.** DCP executed proposals #14–17. Proposal #17 returned TaskManager to its Gnosis v9 root and PaymentManager to its Gnosis v4 root. Both held zero BREAD after execution. DCP's stored HybridVoting quorum is two and its support threshold is 50%. The commands below document the recovery and allow read-only verification with `status()`. [Restoration transaction](https://gnosis.blockscout.com/tx/0x0616eadf642bc84610c5d6f360370f954c2dcb152078210baa8149bf90ed1e60)

Run these commands from the repository root. They follow the [per-chain Forge workflow](PROTOCOL-SECURITY-UPGRADE.md) and target DCP's installed Gnosis governor. Forge loads `PRIVATE_KEY` or `DEPLOYER_PRIVATE_KEY` from the environment or this checkout's local `.env`. If both are present, `PRIVATE_KEY` takes precedence. Opening the proposals requires `0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9`. The script checks the address before signing. A voter can use their own eligible address as described below.

Set these shell variables whenever you open a new terminal.

```sh
export FOUNDRY_PROFILE=production
DCP=script/upgrades/DCPRecoveryBallot.s.sol:BroadcastDCPRecovery
RPC=gnosis
```

## 1. Open the membership, proposer and quorum votes

```sh
forge script "$DCP" --sig 'open()' --rpc-url "$RPC" --broadcast --slow &&
forge script "$DCP" --sig 'approveInitial()' --rpc-url "$RPC" --broadcast --slow &&
forge script "$DCP" --sig 'status()' --rpc-url "$RPC"
```

`open()` opens any missing initial proposals. The three 10-minute voting windows overlap. `approveInitial()` finds their mined IDs and votes 100% for the approval option on each. `status()` prints the IDs, UTC deadlines and recorded turnout. Share the IDs with the other eligible DCP members as soon as they open. If you ran an earlier version, rerun `open()` and `approveInitial()` to pick up the proposer-permissions vote. Existing reviewed ballots retain their own IDs and deadlines.

- **Removal** strips `0xeb60269d22d0c406ba605728aac81c87fd81d2b3` of its Neighbor seat and bars that address from all four existing DCP roles.
- **Proposer permissions** clears Neighbor’s right to create proposals in HybridVoting and DirectDemocracyVoting. Neighbors retain their voting rights. Delegates can still propose in both governors, including the designated proposer. Agent retains its existing HybridVoting permission.
- **Quorum** raises DCP’s HybridVoting minimum from zero to two eligible voting addresses. The weighted support threshold stays at 50%.

If quorum is already two when the proposer-permissions ballot finalizes, that ballot also needs two distinct eligible voters. To approve just the new ballot after running an earlier version, use `forge script "$DCP" --sig 'approve(string)' proposers --rpc-url "$RPC" --broadcast --slow` after `open()`.

A second eligible member who approves can vote using the displayed IDs in the governance interface. To use Forge, they run the setup above in their own checkout and set `DCP_SIGNER` to their own public Gnosis address. Their existing local key must match that address.

For the December 10 proposals **#14 removal, #15 proposer permissions, and #16 quorum**, one full approval per proposal was already recorded at finalized Gnosis block 49,723,406. A fork of that block executed all three with those votes after the last deadline of 22:13:25 UTC. With that result the second voter is needed for **treasury restoration** in step 2. The proposer can settle step 1 and wait until the second voter is available to open the new 10-minute window.

```sh
export DCP_SIGNER='YOUR_PUBLIC_GNOSIS_ADDRESS'
forge script "$DCP" --sig 'approveInitial()' --rpc-url "$RPC" --broadcast --slow
```

## 2. After all three initial deadlines, finalize and open treasury restoration

The first three ballots cover DCP membership and governance. The fourth asks whether DCP should opt both treasuries back into Poa's shared Gnosis upgrades. TaskManager handles task bounties and PaymentManager handles distributions. Approval changes both beacons from fixed code to mirrors. A later upgrade to either shared implementation will then reach the corresponding DCP treasury. The first three decisions take effect when settled, even if DCP waits to open the treasury vote.

Run from the proposer's terminal after the latest of the three printed deadlines. Have a second eligible voter ready before running `openRestoration()`. You can finalize the initial votes first and open restoration when that voter is available.

```sh
forge script "$DCP" --sig 'settleInitial()' --rpc-url "$RPC" --broadcast --slow --gas-estimate-multiplier 200 &&
forge script "$DCP" --sig 'openRestoration()' --rpc-url "$RPC" --broadcast --slow &&
forge script "$DCP" --sig 'approve(string)' restore --rpc-url "$RPC" --broadcast --slow &&
forge script "$DCP" --sig 'status()' --rpc-url "$RPC"
```

`settleInitial()` finalizes wallet removal, proposer permissions and then quorum. `openRestoration()` verifies all three mined outcomes and their current state, then opens one proposal to put TaskManager and PaymentManager back on their respective Poa Gnosis beacons. This starts a fresh 10-minute window. Two distinct eligible addresses must participate, and approval must win. For a manual second vote, connect the second eligible wallet to DCP on Gnosis and open the proposal ID printed by `status()`. Its title is **Restore Decentral Park's TaskManager and PaymentManager to Poa's Gnosis releases**. Select **Restore both treasuries**, allocate 100% if approving, and submit before the printed deadline. Run `status()` from the proposer's terminal to confirm two voting wallets and two full approvals. A second voter who prefers Forge can instead run this in their own signer terminal.

```sh
forge script "$DCP" --sig 'approve(string)' restore --rpc-url "$RPC" --broadcast --slow
```

## 3. After the treasury deadline, finalize and verify

```sh
forge script "$DCP" --sig 'finish()' --rpc-url "$RPC" --broadcast --slow --gas-estimate-multiplier 200 &&
forge script "$DCP" --sig 'status()' --rpc-url "$RPC"
```

Look for an approved, executed batch and verified current state for all four proposals. `status()` is read-only and can be run at any time. If a broadcast is interrupted, use `cast receipt <transaction-hash> --rpc-url "$RPC"` and `status()` to check what mined. Wait for pending transactions to settle before retrying. For an HTTP 429, switch to another Gnosis provider in the same terminal and check what mined before retrying the pending step. Both alternate providers below successfully simulated opening restoration on December 10. Each vote’s deadline runs from its own creation. A defeated proposal needs a separately reviewed new ballot.

```sh
RPC=https://gnosis-rpc.publicnode.com
forge script "$DCP" --sig 'status()' --rpc-url "$RPC" --compute-units-per-second 100
```

A second verified endpoint is `https://gnosis.gateway.tenderly.co`. Use the same `"$RPC"` on subsequent commands. The recovery script locates previously mined matching proposals and votes on the selected chain.

The treasury restoration changes which code the two treasuries use. The 380 BREAD loss and six outstanding bounty commitments still need reconciliation. Neighbor admission is open, so one person can control multiple eligible addresses. Keep both treasuries unfunded pending review of admission and commitments.

## How Neighbor obtained proposal rights

On May 21, 2026, DCP’s signed deployment selected both Neighbor and Delegate as proposal creators in both governors. The same transaction selected Neighbor for QuickJoin. The on-chain inputs establish which roles were selected. They do not record how the frontend populated the form. [Deployment transaction](https://gnosis.blockscout.com/tx/0x7850af51beb32aba5bbd787de177b824da762661472e87a18d6c7ef34bd02220)

On May 28, DCP proposal #3 enabled default Neighbor eligibility so QuickJoin would work. On September 1, the Access v2 migration carried the existing HybridVoting creator list into MembershipAuthority. By then the list included Agent as well. [Proposal #3 execution](https://gnosis.blockscout.com/tx/0x146411d86bae5d788704ae047106ee2274c197775b7af841ac259fa57600f9e6) · [Migration execution](https://gnosis.blockscout.com/tx/0xd1f3c1707ca7495197017fbbd695a17a200a902d343698f30ff92a9d7f69880d)

## Fork rehearsal and protocol scope

DCP's installed governor returned 10 from `MIN_DURATION()` at finalized Gnosis block 49,723,168. Two RPCs also verified the duration boundary using recovery calldata in read-only calls. The four-proposal Foundry sequence passed on a fork of block 49,723,152. All four mined voting periods were exactly 600 seconds. After execution a Neighbor-only wallet had zero proposal-creation permission in both governors and voted successfully on restoration. The designated Delegate retained both creation permissions and opened restoration. The complete schedule is about 20 minutes of voting plus transaction time when both voters are ready. To repeat the keyless simulation, run:

```sh
FOUNDRY_PROFILE=production forge script script/upgrades/DCPRecoveryBallot.s.sol:SimDCPRecovery \
  --fork-url https://gnosis.gateway.tenderly.co --fork-block-number 49723152 -vvv
```

The broader protocol release has separate activation blockers. The revised voting implementations preserve each organization’s settings. Arbitrum Poa can pass a binding decision with one eligible voter under its existing configuration. DCP keeps its separately approved two-voter quorum. See the [protocol security upgrade guide](PROTOCOL-SECURITY-UPGRADE.md) for the per-chain Forge commands and release gates.
