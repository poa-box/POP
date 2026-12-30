# Protocol governance handoff

For new deployments, MainDeploy creates an organization with static module beacons and direct voting. Supply at least one eligible seat in comma-separated `GENESIS_VOTERS`. Choose `GOVERNANCE_QUORUM` from zero through the number of distinct seats and `GOVERNANCE_THRESHOLD_PCT` from 1 to 100. A stored quorum of zero disables the headcount requirement. An affirmative decision still requires a vote. Supply an independent `GOVERNANCE_CANCELLER` and `GOVERNANCE_DELAY` in seconds (minimum two days). The deployer receives no seat. Distinct addresses alone cannot establish independent control.

Only the fixed-cap CONTRIBUTOR role votes and creates binding proposals. A CONTRIBUTOR may vouch for community MEMBER admission. This community role has no governing vote. The executor governs changes to CONTRIBUTOR seats. Initial token issuance is disabled. Before nomination and again after acceptance, supply GOVERNANCE_ORG_DEPLOYMENT_BLOCK at the exact home registry OrgRegistered event for the fresh governance org. Use an RPC with complete logs over the interval. GOVERNANCE_LOG_BLOCK_RANGE sets the per-query block span and defaults to 10,000. The checker verifies a single QuickJoin minter, no auto-join or email voting admissions, closed seat defaults, no manager delegation, and explicit governance grants for every seat. It also checks zero token supply and issuance limits. Fresh canonical deployment bytecode and history are trust inputs. If admission policy changed before handoff, reconcile it separately and review that governance instead of using the fresh-genesis attestation.

The protocol's actual administration must belong to the target-side `ProtocolTimelock`. Its proposer is the organization executor. Anyone can execute the exact scheduled calldata after the fixed delay and within seven days. The independent canceller can veto a pending operation. The reviewed per-controller runtime hash must include the actual immutable proposer and guardian addresses. Runtime authorization masks any additional storage grants. Role grants are constructor-only. Revocation or self-renunciation can permanently disable the controller. Complete and verify a successor handoff before revoking its final proposer, open execution role, or admin. A replacement proposer or guardian requires a governed transfer to another controller. Every data-bearing call passes through the controller’s callChecked with the approved runtime and response hashes plus read-only before and after checks. A single-word zero response fails. Plain native transfers may use empty calldata. Audit all other upgrade, emergency, withdrawal and role-admin rights on each target. The generic handoff scripts cover the two-step ownership interface. Targets using other access systems need their own role grants, revocations and read-back checks.

For the home Hub, register the satellites and run RegisterAndTransfer to nominate the controller. On each satellite, supply SATELLITE_TIMELOCK, SATELLITE_TIMELOCK_RUNTIME_HASH, SATELLITE_PROPOSER, SATELLITE_CANCELLER and SATELLITE_DELAY. Verification checks the exact reviewed controller bytecode and its complete constructor-defined roles. Run PrepareProtocolHandoff to encode the current owner’s nomination, the executor’s scheduling call and the delayed acceptance. Its inputs are HANDOFF_TARGET, HANDOFF_TIMELOCK, HANDOFF_PROPOSER and HANDOFF_SALT. Include the schedule call in a binding governance proposal. Execute the returned acceptance call through the controller once mature. VerifyProtocolHandoff requires the audited controller runtime hash, expected delay and independent canceller in HANDOFF_TIMELOCK_RUNTIME_HASH, HANDOFF_DELAY and HANDOFF_CANCELLER.

Use the same production compiler profile for deployment, nomination and verification. The verifier compares each governance proxy with a locally constructed reference containing its expected immutable beacon. VerifyDeployment is the production release gate. Provide the genesis inputs above, NUM_SATELLITES, GOVERNANCE_TIMELOCK_RUNTIME_HASH, HUB_MAILBOX, and the RPC, mailbox, proposer, canceller, delay and timelock runtime hash for each active satellite (suffix its environment key with _<domain>), the recorded state files and an EXPECTED_HASH_<module name> for every module the gate enumerates. Supply the addresses and audited runtime hashes from the compiler's complete external library link references in GOVERNANCE_LINKED_LIBRARIES and GOVERNANCE_LIBRARY_HASHES (comma separated). Confirm any voting accounts behind shared account beacons have independently acceptable owners. A production handoff requires explicit confirmation that the old signer has no additional protocol permissions and that the receiving target's actual state has changed.

## Remote changes

`RemoteCommand.Release` commits the home chain ID, Hub address, expiry, home action and every active destination in increasing registration-index order. Each destination commits its domain, recipient, fee and action. Include the exact prior implementation for upgrades, the runtime hash from the chain-specific linked build, the runtime hash of each linked dependency and meaningful read-only state assertions (including proxy implementation or beacon checks when calling a proxy). Runtime calls and readbacks accept at most 16 KiB of return data. Use a target view that returns a digest for larger state. An admin action includes both preconditions and postconditions and the hash of its exact return data. Build each chain manifest independently when immutable constructor values or deployed addresses differ.

`PrepareReviewedRelease` in script/plumbing/CrossChainUpgrade.s.sol accepts the ABI-encoded tuple as REVIEWED_RELEASE plus RELEASE_SALT and EXPECTED_GOVERNANCE_EXECUTION_AT. Supply the expected time that the organization can execute its scheduling ballot, accounting for that ballot’s voting duration and configured review delay. The timelock and Hub enforce at least one day for delivery. It returns the timelock, scheduling calldata, delayed execution calldata and the required native fee. Inspect every destination action before voting. Include time for both the governance ballot and both delays when setting release expiry. The scheduled execution may be funded with the stated fee when executed.

The older per-step scripts now require the matching ABI-encoded manifest at REVIEWED_RELEASE_<key>, where key is keccak256(abi.encode(chainId, hub, uint8(kind), typeName, target, version, callData)), rendered as a hexadecimal bytes32. Before handoff the owner may submit a complete release. The preparer and the per-step scripts both derive the native amount from the sum of the destination fees in that manifest. Fund the submitting account for that sum plus transaction gas. After handoff, use the same manifest and RELEASE_SALT to execute the ready operation through the controller. A pending operation reports both scheduling and execution calldata. PrepareReviewedRepair constructs equivalent calls for a destination-only repair from HUB and REVIEWED_REPAIR. Confirm CommandApplied for each destination and its exact envelope digest from CommandDispatched, then independently read the destination state. Dispatch alone proves no remote execution.

## Existing deployments

Hub, Satellite, SwitchableBeacon and ProtocolTimelock are standalone contracts. Updating a global implementation cannot retrofit these contracts. Migrate the home manager and each local manager to matching reviewed wrappers through the current owners. New receivers accept only wire format 0x82. Quiesce the old route and reconcile pending messages and versions before replacing recipients. The new Hub refuses the old broadcast selectors. Selective repairs require an explicit dispatchReviewed destination and expiry. Receivers require consecutive sequences per module or admin target. To discard an expired command, governance approves skipExpired with the original envelope. The Hub checks its previously dispatched digest and expiry, and the receiver must confirm the skip before applying the next sequence. Never redispatch an obsolete manifest as a fresh command.

Existing executor proxies continue to use their original local beacon. An existing switchable beacon's code cannot be replaced in place. Fresh switchable beacons accept mirror roots with the initially approved beacon runtime and verify implementation resolution after a mode change. Pin a reviewed implementation, enforce a policy disallowing recursive mirrors and move downstream privileges to a fresh verified controller if the old arrangement cannot provide the intended custody. Historical scripts and version labels alone do not attest deployed state.

## Existing Poa organization on Arbitrum

The existing home Hub is `0xB72840B343654eAfb2CFf7acC4Fc6b59E6c3CC71`. The release wallet nominated the Poa Executor on March 30, 2026 UTC. The wallet retains the Hub's owner permissions until its nominee accepts. The Gnosis satellite and the two CREATE3 deployers have separate owners. [Original nomination transaction](https://arbiscan.io/tx/0xb3fadae3d36ba6de0f2e8200f641eb3ac57e382470bad564ac3d7f336c4be6be)

Inspect the current Arbitrum Hub owner and nominee at any time.

```bash
export FOUNDRY_PROFILE=production
H=script/deploy/SuccessorHubHandoff.s.sol:SuccessorHubHandoff
forge script "$H" --sig 'status()' --rpc-url arbitrum
```

To rehearse the future cutover and handoff today, run the following keyless model against the December 10 snapshots. It creates two private forks, stages replacement wrappers, applies the six custody calls, exercises the cross-chain wrapper and runs the Poa ballot and timelock. The three previously undelivered legacy messages are a separate production prerequisite. The model advances fork time and never settles those live messages.

```bash
export FOUNDRY_PROFILE=production
ROUTE_HOME_BLOCK=532188506 ROUTE_REMOTE_BLOCK=49724605 \
  ROUTE_HOME_RPC="${ARBITRUM_ARCHIVE:-https://arbitrum.gateway.tenderly.co}" \
  ROUTE_REMOTE_RPC="${GNOSIS_ARCHIVE:-https://gnosis.gateway.tenderly.co}" \
  forge script script/deploy/SuccessorHubHandoff.s.sol:ModelSuccessorHubHandoff
```

### After the reviewed route migration

Use the [three-command retirement procedure](../upgrades/LEGACY-ROUTE-RETIREMENT.md) to permanently seal the legacy Gnosis receiver and migrate both managers, or use the [fully delivered route procedure](../upgrades/LIVE-UPGRADE-REHEARSAL.md#arbitrum-to-gnosis-wrapper-replacement) if every message settles. Every handoff action checks both canonical managers on-chain, the old wrappers' paused state, the replacement wrappers' compiled runtimes and their connection to each other. The existing legacy Hub fails this check. Voting activation and the DCP proposals are separate operations.

For this existing organization, the replacement home Hub's owner will be `PoaArbitrumHubTimelock`. Its sole proposer and canceller is the Poa Executor at `0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41`. Both scheduling an upgrade and cancelling it require the appropriate Poa governance call. Any account can execute an already approved operation between its ready time and seven days afterward. The controller has a fixed minimum delay of two days by default. Keep enough time in that window for a cancellation ballot under the organization's policy. The Gnosis satellite's local owner can still administer its local manager directly. Its owner and pending owner are printed by `inspect()` and `verify()`. CREATE3 deployment rights are also separate from this home Hub handoff.

The commands below discover the actual deployed replacements and deploy the controller deterministically. They use the normal release wallet from the workspace signing environment. `HOME_GNOSIS_RPC` can point at your trusted Gnosis endpoint for the read-only successor check. Optional `HOME_DELAY` is the controller's fixed delay in seconds; choose it before preparing the controller and keep it unchanged throughout the handoff. `HOME_VOTE_MINUTES` defaults to the greater of 10 minutes and the governor's configured minimum. Use the same production compiler build for every phase.

```bash
export FOUNDRY_PROFILE=production
H=script/deploy/SuccessorHubHandoff.s.sol:SuccessorHubHandoff
SIM=script/deploy/SuccessorHubHandoff.s.sol:SimSuccessorHubHandoff

# Rehearse the deployed replacement on a fork. It advances only fork time.
forge script "$SIM" --rpc-url arbitrum

# Deploy the controller and nominate it; the incumbent remains owner for now.
forge script "$H" --sig 'prepare()' --rpc-url arbitrum --broadcast --slow

# Create the binding ballot, then vote with the release member.
forge script "$H" --sig 'propose()' --rpc-url arbitrum --broadcast --slow
forge script "$H" --sig 'inspect()' --rpc-url arbitrum
forge script "$H" --sig 'approve()' --rpc-url arbitrum --broadcast --slow

# Once voting ends and any configured org review delay passes, queue the approved acceptance.
forge script "$H" --sig 'schedule()' --rpc-url arbitrum --broadcast --slow

# After the printed ready time, within the controller's seven-day execution window:
forge script "$H" --sig 'accept()' --rpc-url arbitrum --broadcast --slow
forge script "$H" --sig 'verify()' --rpc-url arbitrum
```

The approval and scheduling commands find the mined proposal by its full acceptance operation, including the successor, timelock policy, checked route state and round. Other eligible members can vote manually on that proposal. Each step can be rerun after confirming its receipt. A rejected or cancelled handoff, or an acceptance whose seven-day execution window has expired, requires a fresh decision. After reviewing the earlier outcome, increment `HOME_HANDOFF_ROUND` and repeat from `propose()`; changing this variable creates a different operation. Keep the selected round through final verification.

Acceptance checks the Hub's nominee, owner, route entry and canonical manager owner. In the same transaction the controller exercises the Hub's owner-only `setPaused(false)` while preserving the live route. For subsequent protocol upgrades, supply the **successor** address as `HUB`, build the reviewed multi-chain manifest, and use `PrepareReviewedRelease` as described under “Remote changes.” Scripts pinned to the retired Hub or requiring the release wallet to own the active Hub cannot authorize new upgrades after the handoff.

At Arbitrum block 532188506 the Executor had a zero owner, no pending caller change and the Poa governor as its only caller. The governor had a zero config admin and the Executor as its governance authority. Both physical beacons were owned by the Executor with no pending owner, following canonical roots owned by the Arbitrum manager. The membership authority reported that same Executor and followed its manager-owned root. The handoff checks these relationships against the reviewed governor v15, Executor v7 and MembershipAuthority v2. A changed implementation or custody arrangement requires a fresh review before using these scripts. Community membership and voting privileges continue to follow Poa’s own organization policy.
