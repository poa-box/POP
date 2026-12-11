# Upgrading an existing organization’s voting contracts

## December 10, 2026 deployment

| Network | Verified on chain | Next step |
| --- | --- | --- |
| Arbitrum One | All 25 candidate runtimes matched the release manifest. The shared roots now select Executor v7, MembershipAuthority v2, DirectDemocracyVoting v15 and HybridVoting v15. Poa retained quorum 0 and 50% support. Both of its governors returned zero for the optional minimum voting duration, review delay and execution window. [Last governor activation](https://arbiscan.io/tx/0x5dd575f13c52f1024362ee3804893d738bb996832e00a1428aab7b67de7496b4) | Voting activation is complete. |
| Gnosis | All 25 candidate runtimes matched the same manifest. Executor v6, MembershipAuthority v1 and both v14 governors remained active. DCP completed its four recovery ballots and retained quorum 2 and 50% support. [Last staging transaction](https://gnosis.blockscout.com/tx/0x4a32ddbbff11c9126b04204e367c3433907f6eabefa6c6872beec1b1552e62c8) | The release wallet can activate the four shared roots and leave the approved Test6 test ballot #40 unexecuted. Under v15, applying that allowlist change would require a fresh vote. [Gnosis commands](#finish-the-gnosis-voting-release) |

ParticipationToken v9 remains active on both chains. External protocol custody, treasury funding and the other staged implementations have separate release procedures. [Release inventory](PROTOCOL-SECURITY-CHANGES.md)

## Finish the Gnosis voting release

Gnosis staging is complete. Run this from the repository root. Forge uses the release signer in the existing local environment. Each line runs only after the preceding command succeeds.

```sh
export FOUNDRY_PROFILE=production
RPC=https://gnosis-rpc.publicnode.com
VOTE=script/upgrades/ActivateProtocolVoting.s.sol:ActivateVotingGnosisWithTest6Reproposal

forge script "$VOTE" --sig 'activateDependencies()' --rpc-url "$RPC" --compute-units-per-second 100 --broadcast --slow &&
forge script "$VOTE" --rpc-url "$RPC" --compute-units-per-second 100 --broadcast --slow &&
forge script "$VOTE" --sig 'verify()' --rpc-url "$RPC" --compute-units-per-second 100
```

The first two owner transactions install Executor v7 and MembershipAuthority v2 through the Gnosis Satellite. The next two install DirectDemocracyVoting v15 and HybridVoting v15. Verification is read-only. DCP keeps its quorum of two, 50% support and organization-controlled timing.

This entry point recognizes one specific historical ballot on the Test6 governor. It verifies the original creation transaction, the current allowlist, and that attempting to execute the old ballot under v15 requires a new proposal. It sends no call to Test6. All other pending binding ballots and fleet checks still apply. The old ballot stays in Test6’s history. A future rollback to a legacy implementation would require a fresh review of historical ballots. Keep new binding proposals coordinated while the four transactions mine. If a transaction is interrupted, allow pending transactions to settle and rerun the same block.

## Who controls releases

The release wallet `0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9` owns the installed Arbitrum Hub and Gnosis Satellite. At the December 10 deployment it still authorized changes to the shared roots on each chain. Each organization’s governor directs that organization’s own Executor.

The Arbitrum Hub has listed Poa’s Executor as its pending owner since March 30, 2026 UTC. The wallet retains owner powers until the nominee accepts. The current Gnosis Satellite has no nominee. Keep the legacy Hub in its existing custody while running the release and route-migration scripts that verify the current owner. The planned successor Hub handoff gives Poa’s Executor sole authority to schedule and cancel upgrades through a two-day timelock after the route migration. A governed Hub would require a Poa decision for its owner-only operations. The Gnosis Satellite, Base relay and external protocols each have their own authority. [Original Arbitrum nomination](https://arbiscan.io/tx/0xb3fadae3d36ba6de0f2e8200f641eb3ac57e382470bad564ac3d7f336c4be6be) · [Handoff procedure](../deploy/PROTOCOL-HANDOFF.md)

To check both installed controllers before or after the Gnosis commands:

```sh
HUB=0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71
SATELLITE=0x4Ad70029a9247D369a5bEA92f90840B9ee58eD06

cast call "$HUB" 'owner()(address)' --rpc-url arbitrum
cast call "$HUB" 'pendingOwner()(address)' --rpc-url arbitrum
cast call "$SATELLITE" 'owner()(address)' --rpc-url https://gnosis-rpc.publicnode.com
cast call "$SATELLITE" 'pendingOwner()(address)' --rpc-url https://gnosis-rpc.publicnode.com
```

## Preparing a voting upgrade

The new voting implementation takes its first binding snapshot when someone creates a proposal. A pending executable proposal from an earlier implementation must be submitted and voted on again. Before switching a beacon, complete or retire outstanding proposals, including any proposal that repairs the electorate. Preserve their governance IDs and finalization receipts.

## Identify the existing authority

Read the governor, its EIP-1967 beacon, the beacon owner and mode, the Executor, its allowed caller, the MembershipAuthority and its Executor from the intended chain. Match all addresses and runtime hashes to the organization’s approved deployment. Check who controls membership policy and every token or proxy used for voting. A checkpoint interface alone does not establish the integrity of an asset. Check that every underlying beacon owner and upgrade path meets the organization’s custody requirements.

For a native organization, upgrade or pin its authority and Executor to compatible reviewed implementations under its existing governance. The Executor must point to the same unpaused authority as the governor. The authority must implement both `electorateVersion()` and `electorateVersion(uint256)`. Each binding voting class needs an existing role or group, and a token class needs a block-number clock and historical votes. If the organization requires a participation-token class, verify that asset against its organization registry entry and decide whether its lifetime supply and issuance limits are suitable.

For a Hats-based organization, keep a working legacy or dual-read governor active while completing the organization-specific seed, parity and authority-pointer ceremony. Use the archived Access v2 runbook to identify its deployment generation. Establish a working proposer and enough eligible voters in the new authority. A governor whose old implementation cannot execute the necessary repair must remain on its current pin while its authorized beacon owner and members arrange a viable upgrade. An ABI-compatible migrator cannot create missing owner or voter consent.

## Rehearse a per-organization pin

`RehearseVotingCutover` runs on a fork. It creates a real proposal with the current governor, votes with the supplied members, advances time, checks the Executor’s receipt, and verifies the reviewed voting implementation is active. It then passes a second, benign binding proposal with the new governor. The script returns the exact first proposal calldata. It has no broadcast or private-key step.

| Input | Value |
| --- | --- |
| `CUTOVER_GOVERNOR` | Existing HybridVoting proxy |
| `CUTOVER_CREATOR` | Member authorized to propose before and after the cutover |
| `CUTOVER_WITNESSES` | Comma-separated voters able to pass both ballots. Include a permitted proposer in this list for the on-chain readiness check. |
| `CUTOVER_AUTHORITY` | Reviewed, unpaused authority already installed on the organization’s Executor |
| `CUTOVER_IMPL`, `CUTOVER_IMPL_HASH` | New governor implementation address and independently reviewed deployed runtime hash |
| `CUTOVER_FACTORY`, `CUTOVER_FACTORY_HASH` | GovernanceFactory address providing `validateElectorate` and its independently reviewed deployed runtime hash |
| `CUTOVER_CLASSES` | Optional ABI encoding of `(uint8,uint8,bool,uint256,address,uint256[])[]` for `setClasses`. Fields are strategy, slice percentage, quadratic flag, minimum balance, voting asset and role/group subjects. |

```sh
FOUNDRY_PROFILE=production forge script \
  script/upgrades/RehearseVotingCutover.s.sol:RehearseVotingCutover \
  --fork-url "$RPC_URL" -vvv
```

The atomic batch pins the governor, sets its already-prepared authority, optionally updates its classes and checks the resulting electorate. A failed check rolls back the full batch. Make sure the recorded, stable class-subject bindings also describe the intended voters. The procedure requires the organization’s Executor to own the governor’s switchable beacon. A governor using a directly held shared beacon must use the shared-release procedure below.

The witnesses must include enough distinct eligible voters to meet the organization’s quorum, with sufficient class power to reach its configured support threshold. A zero-headcount setting still needs one voter with positive power for any action to win. The proposer may be distinct from the voters. Give newly activated voters time to become eligible and wait for a completed source block for token checkpoints. The validator can count distinct addresses. Control of the corresponding keys and their availability require separate confirmation by the organization.

Review the returned calldata and submit it through ordinary governance. Include the full action batch in the proposal materials. Vote on option index zero to approve. Leave the last option’s batch empty for rejection. The proposer chooses the voting duration within the governor’s existing bounds (Hybrid 10 minutes to 30 days, Direct 1 minute to 30 days). Each organization can use its Executor to call `setBindingTiming(minimumVoteMinutes, reviewDelaySeconds, executionWindowSeconds)` on its governor. Zero is the default for each field. A binding action then becomes executable once voting closes and has no expiry. Read `proposalPolicy(id)` for the actual first execution time and inclusive expiry. Later timing changes apply to future ballots. If the organization sets an expiry, allow time for an execution transaction to reach a block after the voting and review periods. Verify a successful receipt contains the affirmative `Winner` with execution confirmed and `BatchExecuted` from the expected Executor for the same proposal ID and action count. Read the new beacon implementation, authority and class configuration. Complete the post-cutover benign ballot with independently controlled voters before transferring external protocol authority.

The migration shell tools locate the signed creation transaction by its sender, governor and exact calldata hash, then read its mined proposal ID. The KUBI helper persists the verified ID and input digest. An older saved ID requires the original creation transaction hash in the corresponding `.id.creation-tx` file and the same ballot parameters before the script will vote or finalize it. Superseded one-option ballots need a fresh vote.

## Shared-beacon releases

For **HybridVoting v15 and DirectDemocracyVoting v15**, run the per-chain Forge entry points `SimArbitrum` and `SimGnosis`. Their `RehearseGovernorFleet` step switches both voting beacons plus MembershipAuthority, ParticipationToken and Executor on disposable forks. It checks which registered governors follow the new implementations, inventories unfinalized binding proposals and validates the electorate for each active Hybrid governor. The December 10 inventories include the reviewed voter witnesses. To supply a different witness list set `CUTOVER_WITNESSES_<governor-address>` using the address spelling printed by Foundry’s `vm.toString(address)`. A Direct governor that controls an Executor requires a separate voter proof. Wave G retired six named Gnosis organizations. Preserve their existing closed governance and proxy bindings. Review any other missing or mismatched authority before changing the shared beacon. [Per-chain Forge commands](PROTOCOL-SECURITY-UPGRADE.md#full-protocol-release) · [Fleet rehearsal](RehearseGovernanceBlockers.s.sol)

### Activate the installed shared voting roots

Stage the reviewed 25-candidate package on the intended chain first. The native operator script then verifies the installed controller, manager, registry, historical implementations, canonical root addresses and staged bytecode. It rehearses the intended changes on a disposable copy of current state and checks pending executable ballots, retired organizations, membership and reachable voting power before collecting an owner transaction. The script reads the same local signer configuration as the staging scripts. [Package staging](PROTOCOL-SECURITY-UPGRADE.md) · [Voting operator script](ActivateProtocolVoting.s.sol)

For Arbitrum One, run the following from the repository root. To rehearse a phase, omit `--broadcast`. Each phase must have completed on-chain before rehearsing the next one against a public RPC.

```sh
export FOUNDRY_PROFILE=production
RPC=arbitrum
VOTE=script/upgrades/ActivateProtocolVoting.s.sol:ActivateVotingArbitrum
forge script "$VOTE" --sig 'activateDependencies()' --rpc-url "$RPC" --broadcast --slow &&
forge script "$VOTE" --rpc-url "$RPC" --broadcast --slow &&
forge script "$VOTE" --sig 'verify()' --rpc-url "$RPC"
```

For a Gnosis cutover that requires every legacy binding ballot to be resolved first, set `VOTE=script/upgrades/ActivateProtocolVoting.s.sol:ActivateVotingGnosis` and `RPC=https://gnosis-rpc.publicnode.com` and use the same three commands. To leave the identified Test6 test ballot unexecuted, use the [Gnosis commands](#finish-the-gnosis-voting-release) above. At Gnosis block 49,723,754 DCP's four recovery ballots had executed. Test6 proposal #40 still required a governance disposition under the installed governor. Its approved action replaces Test6's email-join allowlist. Test6 can inspect the signed proposal and rehearse its exact effect with `FOUNDRY_PROFILE=production forge script script/upgrades/ReviewTest6Proposal40.s.sol:ReviewTest6Proposal40 --rpc-url https://gnosis-rpc.publicnode.com`. The script reads its status and stops while it is unresolved. The release does not execute that decision for Test6.

`activateDependencies()` upgrades only Executor v6 to v7 and MembershipAuthority v1 to v2. `run()`, the default entry point, upgrades DirectDemocracyVoting v14 and then HybridVoting v14 to v15. It checks the installed ParticipationToken v9 or separately activated v10 and exercises the voting assets against the configured electorate. Token issuance changes require their own release. No call writes an organization's quorum, support threshold, membership, or reward policy. The main governor postcondition checks Poa's stored quorum zero / 50% on Arbitrum or DCP's quorum two / 50% on Gnosis.

Each beacon change is one transaction. The owner controls the installed local controller, and registered organizations retain their own proposal and membership permissions. Coordinate the cutover with the affected organizations so proposals and membership remain stable between the last fleet check and inclusion of the voting transactions. A newly opened legacy executable proposal requires a decision under the installed governor or a new vote under v15. If a broadcast stops early, wait for pending transactions to settle and rerun the same phase. The script verifies and skips roots already on this release. Use `verify()` after mining to check the current roots and main governor.

The older `UpgradeGovernanceSecurity.s.sol` entry points specify v11 for both governors. The v15 candidates are in the current release plan. Its staging transaction deploys those candidates. Shared-beacon activation requires a separately authorized controller transaction for each affected root.

A registry inventory covers contracts registered there. Inventory independent deployments and any older registries before a coordinated release. Rehearse against a recent block, record the chain, block and runtime hashes, and recheck voter permissions and mirror status immediately before execution. The script’s fleet check runs off-chain. A governance or membership change between rehearsal and execution can change the outcome. A per-org pin with the atomic on-chain readiness check avoids that interval for its own cutover.


## Direct-democracy target authority

A DirectDemocracyVoting allowlist covers each write in the standard Executor and ProtocolTimelock envelopes, including the recipient of a native transfer and each action in a scheduled batch. A restricted organization using a controller must allowlist the controller and each ultimate write target. The governor checks at ballot creation and again immediately before dispatch. For a target removed after scheduling, the controller guardian or proposer must also cancel any outstanding operation. The controller's independent delay and expiry still apply.

Treat other authorized forwarders, managers, bridges, upgradeable proxies and dispatchers as grants of their full downstream authority. The governor cannot infer which contracts an arbitrary third-party ABI might call. Use a narrowly scoped adapter when the organization needs a smaller grant. Timelock precondition and postcondition queries are static reads.

A valid subject can still have no eligible voting power. For a governed change to classes, subjects, membership or quorum, make the final action in that same decision a call to the reviewed GovernanceFactory.validateElectorate(governor, witnesses). Supply distinct active voters with enough power to reach the new threshold and headcount, as well as a current proposal creator. A failed validation then rolls back the whole change. Allow enough time for an applicable block-number token checkpoint before activating new voting power.
