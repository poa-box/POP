# Rehearsing the protocol security upgrade

For the completed Arbitrum and Gnosis voting upgrades, see the [December 10 deployment record](VOTING-CUTOVER.md#december-10-2026-deployment). The pinned simulations below replay the state before those transactions.

The September Wave G release deployed versioned code with the same CREATE3 deployer on Gnosis and Arbitrum. Each chain's owner then used its installed controller to register a version and change the root beacon. The new rehearsal uses the same staging, two-surface version probe and local owner routes. The historical Wave G salts are occupied. The generic release helper that calls `executeReviewed` requires replacement Hub and Satellite contracts. [Wave G release record](../accessv2/WAVE-G.md)

The [live deployment and fork rehearsal](LIVE-UPGRADE-REHEARSAL.md) records matched source revisions, deployment receipts, chain-specific activation results and the cross-chain queue.

## Full protocol release

HybridVoting v15 and DirectDemocracyVoting v15 govern how proposals pass. Executor v7 carries out the actions a governor approves. Each has its own implementation and beacon. Changing the Executor leaves the voting logic in the installed governors untouched.

The Arbitrum and Gnosis package contains 25 deployments. Alongside both voting contracts and the Executor, it includes MembershipAuthority, ParticipationToken, GovernanceFactory, the organization registry and deployer, EducationHub, TaskManager, PaymentManager, PaymasterHub, AuthorityRouter, UniversalAccountRegistry, the passkey wallet and its recovery fallback, and nine linked libraries. The Hub/Satellite replacement and the Base relay have separate deployment paths.

The [release change inventory](PROTOCOL-SECURITY-CHANGES.md) explains the behavior change and reason for each implementation. DCP executed its four recovery ballots through its installed v14 governor and v6 Executor. Both treasury beacons now follow their shared Gnosis roots. DCP’s six outstanding bounties need 280 BREAD across three projects. The [Gnosis voting operator](VOTING-CUTOVER.md#finish-the-gnosis-voting-release) can leave Test6 #40 unexecuted and require a fresh vote to change its allowlist. Voting v15 snapshots each organization’s configured quorum and support threshold. Under Arbitrum Poa’s existing configuration one eligible voter can pass a binding decision. DCP’s approved quorum requires two. Both organizations have a 50% support threshold.

From the repository root, use the same per-chain Forge workflow as Wave G. These two commands use the December 10 reviewed inventories and require no key.

```sh
export FOUNDRY_PROFILE=production
release=script/upgrades/UpgradeProtocolSecurity.s.sol
forge script "${release}:SimArbitrum" --fork-url "${ARBITRUM_ARCHIVE:-https://arbitrum.gateway.tenderly.co}" --fork-block-number 532173849
forge script "${release}:SimGnosis" --fork-url "${GNOSIS_ARCHIVE:-https://gnosis.gateway.tenderly.co}" --fork-block-number 49723754
```

The simulations exercise the installed controllers, voting beacons and the chain-local sequence on disposable fork state. The separate release checker gathers archival evidence across networks and tests the Base relay and custody. A successful chain-local simulation alone does not establish release clearance. Use the bundled [reviewed package](../config/protocol-security-candidates.json) for these no-argument Forge entry points.

| Operator action | Entry point | Effect |
| --- | --- | --- |
| Rehearse the full release | `python3 -B script/upgrades/rehearse_protocol_release.py` | Runs the fork simulations and release checks, including the voting contracts on both chains. |
| Dry-run only the candidate deployments | `UpgradeProtocolSecurity.s.sol:SimStageGnosis` or `:SimStageArbitrum` | Checks all 25 implementations and libraries on the corresponding fork. |
| Stage on one chain after authorization | `UpgradeProtocolSecurity.s.sol:BroadcastStageGnosis` or `:BroadcastStageArbitrum` | Uses the local signer when invoked with `--broadcast`. Deploys missing candidate bytecode and leaves the live proxies on their existing implementations. |
| Activate the voting upgrade | [Per-chain dependency, governor and verification commands](VOTING-CUTOVER.md#activate-the-installed-shared-voting-roots) | After staging, activates Executor v7 and MembershipAuthority v2, then both v15 voting roots. The compatible ParticipationToken keeps its current version. |

To verify the organization's configured policy through its own governor and Executor, run the following keyless fork checks. Each uses existing eligible members, confirms the proposal snapshot and verifies a change to the organization's token name on the fork. The Arbitrum check tests zero votes and one vote. The Gnosis check tests one vote and two votes with DCP's restored settings.

```sh
probe=script/upgrades/SimOrgVotingPolicy.s.sol:SimOrgVotingPolicy
forge script "$probe" --fork-url "${ARBITRUM_ARCHIVE:-https://arbitrum.gateway.tenderly.co}" --fork-block-number 532173849
forge script "$probe" --fork-url "${GNOSIS_ARCHIVE:-https://gnosis.gateway.tenderly.co}" --fork-block-number 49723754
```

At the December 10 pins the voting rehearsal tested both voting beacons and their three dependencies. Gnosis has six deliberately retired organizations whose zero-authority state must be preserved. Ten closed Test6 ballots (31–39 and 41) had zero voting power. Proposal 40 had an approved action that replaced Test6’s email-join allowlist when finalized through its installed v14 governor on a disposable fork. Its live disposition matters before switching Test6 to v15. To rehearse the result of finalizing it first, run `SimGnosisAfterProposal40` using the same Gnosis fork as above. The [release runbook](LIVE-UPGRADE-REHEARSAL.md) lists the other activation conditions.

## Outstanding production actions after voting

The December 10 checks below are independent of the four Gnosis voting-root changes. Refresh the balances and queue before their respective migrations.

| Component | What still needs to happen |
| --- | --- |
| Arbitrum → Gnosis governance route | Use the [retirement commands](LEGACY-ROUTE-RETIREMENT.md) to verify the three superseded dispatches, migrate the two managers and permanently seal the old receiver. The current wallet owns the legacy wrappers. Keep the March nomination pending while migrating. After the successor route is active, use Poa governance to transfer the replacement Hub to the timelock whose proposer and canceller are both Poa’s Executor. [Route procedure](LIVE-UPGRADE-REHEARSAL.md#arbitrum-to-gnosis-wrapper-replacement) · [Handoff commands](../deploy/PROTOCOL-HANDOFF.md#existing-poa-organization-on-arbitrum) |
| Treasury | Arbitrum Poa’s TaskManager held 15 USDC against 7.911 USDC in open commitments. Its project allocations need Poa approval. DCP’s TaskManager held zero BREAD against 280 BREAD in open commitments across projects 2, 3 and 4 (80, 100 and 100 BREAD). DCP must reconcile the obligations and authorize the resulting budgets before activating TaskManager v10. Its four recovery votes already restored the shared treasury roots. [Treasury reconciliation](TREASURY-REHEARSAL.md) |
| Paymasters | At Arbitrum block 532188506 and Gnosis block 49724605 the backing shortfalls were 0.000005689291331510 ETH and 0.22143172575 xDAI, respectively. Reconcile live claims and funding before activating v21. [Paymaster procedure](PAYMASTER_LIQUIDITY_MIGRATION.md) |
| Other modules and Base | Wallet adoption, factory and registry activation, router replacement and issuer configuration have module-specific checks. Base cash-out still requires historical order reconciliation, transmitter correction and a verified provider callback. External protocols retain their own administrators until each target grants Poa authority. [Module inventory](PROTOCOL-SECURITY-CHANGES.md) · [Base operator checks](GOVERNANCE-AND-CASHOUT-GATES.md#base-orders-and-funded-bridge) |

## Release scope

The Executor ceremony covers the change from the verified v6 implementation at `0xF731bC1019C7518077e490842b14400fA8Ff1791` to the current repository build. Its predecessor Keccak-256 hash is `0x26c032ec40fade8efae386101ac5b0f5efa5da2c9ed9b2a51a86f91e7d5f9742`. The script checks this hash, the compiled CREATE3 deployer runtime, the recorded controller and manager runtimes, the registry's v6 and latest records, the root beacon, both sides of the manager/controller relationship and the historical signing authority. Changes in those inputs require fresh release preparation.

The candidate package also stages the remaining audited beacon implementations, their nine externally linked libraries, the GovernanceFactory and the version-aware wallet fallback. Staging deploys bytecode. Each beacon upgrade or factory pointer change needs its own approved transaction and its own migration checks.

| Pinned chain | Fork block | Registered Executor proxies following the root |
| --- | ---: | ---: |
| Gnosis (100) | 49450110 | 9 |
| Arbitrum One (42161) | 527219783 | 1 |

Arbitrum rehearsals also passed at blocks 527215385 and 527218524. The final Executor and staging runs used finalized block 527219783 (hash `0x50e38e30c0ee8fa8f68fc85b9d995fb89dd381ff402b9aa0ebe30a18bd9f599f`). Use an archive RPC when replaying historical snapshots.

All 25 package addresses were empty on both pinned chains. All 25 name/version pairs returned the registry's specific `VersionUnknown` error on both chains. The predicted v7 Executor is `0x33Ec984e242dA3327c2f066f459F332b3bb9AA59` on both. Check both current chains again before choosing a version. A reused address is acceptable for a staging retry only when the installed runtime matches the reviewed plan.

## Build and rehearse

The no-argument Forge commands above already have the reviewed package. To independently regenerate it, use the production profile, Solidity 0.8.33, Cancun, via IR and 200 optimizer runs. A clean output directory supplies the compiler references used to link each artifact and to substitute deployment addresses into immutable references. Use a fresh directory or an existing build with exactly one build-info file. From the repository root run

```sh
export FOUNDRY_PROFILE=production
forge build src --ast --build-info --extra-output storageLayout --out out-security-candidates
plan=script/config/protocol-security-candidates.regenerated.json
python3 -B script/upgrades/prepare_candidate_staging.py out-security-candidates \
  --library-version protocol-security-1 --output "$plan" \
  --candidate Executor=v7 --candidate HybridVoting=v15 --candidate DirectDemocracyVoting=v15 \
  --candidate MembershipAuthority=v2 --candidate TaskManager=v10 --candidate OrgDeployer=v22 \
  --candidate OrgRegistry=v4 --candidate ParticipationToken=v10 --candidate EducationHub=v6 \
  --candidate PaymentManager=v5 --candidate PaymasterHub=v21 --candidate AuthorityRouter=v2 \
  --candidate UniversalAccountRegistry=v5 --candidate PasskeyAccount=v4 \
  --candidate GovernanceFactory=protocol-security-1 --candidate PasskeyAccountRecoveryFallback=protocol-security-1
cmp "$plan" script/config/protocol-security-candidates.json
```

Review the generated versions, predicted addresses, runtime hashes and SHA-256 digest. The following digest identifies the reviewed package at the time of these rehearsals. A source, compiler-setting or library change requires a fresh review and digest. Foundry must have read access to the plan.

```sh
digest=0xbdc3f361b864761994f0fbd04d27d8e925d247b6db34f39faebbd47b05c3541a
stage=script/upgrades/StageSecurityCandidates.s.sol
executor=script/upgrades/UpgradeProtocolExecutor.s.sol

forge script "${stage}:StageSecurityCandidates" --sig 'run(string,bytes32)' "$plan" "$digest" \
  --fork-url gnosis --fork-block-number 49450110

forge script "$stage:SimSecurityCandidateStaging" --sig 'run(string,bytes32)' "$plan" "$digest" \
  --fork-url gnosis --fork-block-number 49450110
forge script "$stage:SimSecurityCandidateStaging" --sig 'run(string,bytes32)' "$plan" "$digest" \
  --fork-url arbitrum --fork-block-number 527219783
forge script "$executor:SimExecutorUpgrade" --fork-url gnosis --fork-block-number 49450110
forge script "$executor:SimExecutorUpgrade" --fork-url arbitrum --fork-block-number 527219783

factory=script/upgrades/RehearseGovernanceFactory.s.sol:RehearseGovernanceFactory
forge script "$factory" --sig 'run(string,bytes32)' "$plan" "$digest" \
  --fork-url gnosis --fork-block-number 49450110
forge script "$factory" --sig 'run(string,bytes32)' "$plan" "$digest" \
  --fork-url arbitrum --fork-block-number 527219783

forge script script/upgrades/SimArbitrumFreshOrganization.s.sol:SimArbitrumFreshOrganization \
  --sig 'runFresh(string,bytes32)' "$plan" "$digest" \
  --fork-url arbitrum --fork-block-number 527221034 --rpc-timeout 90 --fork-retries 3
```

`SimExecutorUpgrade` first deploys the v7 runtime on its fork, then calls the installed Gnosis Satellite's `upgradeBeaconDirect` or the Arbitrum Hub's `upgradeBeaconLocal` as its actual owner. It verifies the manager-owned beacon, registered version and latest implementation. It cross-checks the organization's recorded Executor against its module proxy. For every registered Executor proxy it checks the ERC-1967 beacon slot, the registry's beacon and the actual proxy runtime with its immutable beacon address. It then reads the physical beacon's implementation. For each following proxy the rehearsal compares the owner, governor, authority, pause, ETH balance, pending caller change and authorization of its registered QuickJoin and ZK-email minters across the switch. For an unpaused Executor with a governor, it exercises a checked read through the real proxy from the configured governor address on the fork. This last step exercises Executor dispatch. A full proposal rehearsal separately exercises voting and finalization.

`StageSecurityCandidates` is the transaction-producing entry point. Running it using the same arguments above, without the broadcast flag, lets Forge simulate the deployment transactions separately. Both full transaction dry runs passed at the recorded blocks. Before staging, it verifies the installed manager/registry ownership and every proposed name/version on the target chain. It stages dependencies before their consumers and tolerates a retry after a partial deployment. `VerifySecurityCandidateStaging` with the same file and digest reads every installed runtime hash.

For **approved full-package staging**, the per-chain entry points load the reviewed plan and digest themselves. On an explicit broadcast they use the existing local signer configuration (`PRIVATE_KEY` or `DEPLOYER_PRIVATE_KEY`) and verify the signer's address. The Gnosis example below stages the package. For Arbitrum use `BroadcastStageArbitrum` and the Arbitrum RPC. The verification command checks all 25 deployed runtimes. Activating voting, switching the factory and migrating the other contracts are subsequent operations.

```sh
export FOUNDRY_PROFILE=production
forge script script/upgrades/UpgradeProtocolSecurity.s.sol:BroadcastStageGnosis \
  --rpc-url gnosis --sender 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9 --broadcast --slow
forge script script/upgrades/StageSecurityCandidates.s.sol:VerifySecurityCandidateStaging \
  --sig 'run(string,bytes32)' script/config/protocol-security-candidates.json \
  0xbdc3f361b864761994f0fbd04d27d8e925d247b6db34f39faebbd47b05c3541a --rpc-url gnosis
```

`RehearseGovernanceFactory` reproduced the Wave G factory update through each installed controller on both forks. It staged OrgDeployer v22 at `0x930dBA7EfC91418397CF572036BB6584b824fE0B` and GovernanceFactory at `0x73Abf3B0F40DdeDFEc79A615F9F0B4E273B4362B`, upgraded the OrgDeployer root, then updated its factory pointer via the manager's admin call. It verified every storage write to the OrgDeployer proxy during the pointer update, its twelve other namespace words, the AccessFactory and ModulesFactory addresses, and the organization registry's owner and list. This fork exercise covers the cutover. Before opening organization creation, activate the compatible governance modules and rehearse creation with the intended electorate. The new OrgDeployer calls the factory's electorate validation during deployment. The factory reads the authority's global and subject electorate versions and, for token voting, the token's vote checkpoints.

At Arbitrum block 527221034 (`0xf262adcfee0032df18a841cea947c25bbe0d2ab5abe0215ee379d7d52ace8d1b`), `SimArbitrumFreshOrganization` exercised a fresh static organization through the real deployer and switched factory. **OrgRegistry v4 is a prerequisite for static genesis.** The installed v2 reverted with `AutoUpgradeRequired()` during the factory's first registration. With v4 and the reviewed Executor, HybridVoting, DirectDemocracyVoting, MembershipAuthority and ParticipationToken implementations, genesis completed. Three synthetic addresses held closed governance seats, a distinct founder received no voting seat, and the Executor renounced bootstrap ownership. Two members passed a binding proposal at quorum two and 67% support threshold. The new governor used the Executor to change the organization's token name and check its resulting value.

The fresh-genesis script temporarily installs the six dependency roots on its disposable fork. Before voting, it restores their original implementations and registry latest versions, checks the existing organization's governor configuration and confirms the five fresh module proxies remained pinned. The production rollout still requires separate approval for existing organizations that mirror shared roots.

For the EducationHub physical proxies, OrgRegistry root and the separate AuthorityRouter singleton replacement, use the [registry and module cutover](REGISTRY-MODULES.md).

## Running the Executor script directly with Forge

The Wave G workflow used a keyless production-profile fork simulation followed by a separately signed command for each chain. To rehearse the v6 → v7 Executor upgrade directly, run these two commands from the repository root. No private key or `.env` setup is required.

```sh
export FOUNDRY_PROFILE=production
executor=script/upgrades/UpgradeProtocolExecutor.s.sol
forge script "${executor}:SimExecutorUpgrade" --fork-url gnosis --fork-block-number 49450110 -vvv
forge script "${executor}:SimExecutorUpgrade" --fork-url "${ARBITRUM_ARCHIVE:-https://arbitrum.gateway.tenderly.co}" --fork-block-number 527215385 -vvv
```

These commands cover the Executor on each fork. The Python command above also checks the other contracts, both chains' outstanding release conditions and the Base relay. Neither rehearsal requests a key or signs a public transaction.

**For approved implementation staging**, `StageExecutorUpgrade` uses the installed CREATE3 owner. With the historical local environment setup, Forge reads `PRIVATE_KEY` or, if absent, `DEPLOYER_PRIVATE_KEY` on an explicit broadcast. The staging script checks its address against the expected owner before signing. If both variables are absent, the entry point still supports a Forge-configured signer for that address. The same behavior applies to the 25-candidate `StageSecurityCandidates` entry point. [Wave G signing implementation](../accessv2/UpgradeWaveG.s.sol)

The following is the historical command shape for **staging the Executor implementation on one chain**. Select the intended chain and use a current reviewed fork result before submitting it. Loading an existing local `.env` in this subshell makes its variables available to Forge. The key value stays out of the command line.

```sh
(
  set -ea
  . ./.env
  set +a
  FOUNDRY_PROFILE=production forge script script/upgrades/UpgradeProtocolExecutor.s.sol:StageExecutorUpgrade \
    --rpc-url gnosis --sender 0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9 --broadcast --slow
)
```

Staging leaves existing Executor proxies on v6. For activation, `PrepareExecutorUpgrade` checks each follower and returns the sender, controller and calldata for the reviewed owner transaction on that chain. Run it after staging, then use `VerifyExecutorUpgrade` after that owner transaction has been mined.

```sh
export FOUNDRY_PROFILE=production
executor=script/upgrades/UpgradeProtocolExecutor.s.sol
chain=gnosis
# After staging
forge script "${executor}:PrepareExecutorUpgrade" --rpc-url "$chain"
# After the owner executes the reviewed controller call
forge script "${executor}:VerifyExecutorUpgrade" --rpc-url "$chain"
```

The full release still has outstanding conditions at the recorded blocks. [Preparation and verification](#preparing-an-authorized-release) · [Release conditions](LIVE-UPGRADE-REHEARSAL.md)

## Preparing an authorized release

1. Compare each installed predecessor and its linked libraries to its verified source revision. Use the production storage comparison for that exact revision. An unmatched library prevents signing off on its parent implementation. Reconcile pending governance actions and finish the per-module migration rehearsals below.
2. Re-run the stages at finalized blocks close to the intended release. After review, the installed CREATE3 owner can use the separate staging entry points. The Executor-only alternative is `StageExecutorUpgrade`. For each chain verify the candidate deployment before any cutover.
3. Run `PrepareExecutorUpgrade` on the target chain. It returns the expected sender, controller and exact local upgrade calldata. The historical controller checks the sender and registers the version. It cannot bind the predecessor hash as an atomic execution condition. Recheck predecessor and owners immediately before authorized submission, and use the reviewed-release path if custody or wrappers have changed. These two local calls require separate authorization on their respective chains.
4. Run `VerifyExecutorUpgrade` independently on both chains. Both preparation and postflight require at least one registered proxy following the root. Postflight verifies the registered v7 address and code hash, root resolution and every following organization's physical proxy and v7 getter. The root change also reaches the six retired Gnosis organizations' mirror proxies. A global upgrade does not migrate those organizations' memberships.
5. Activate other candidates only through their corresponding migration paths. Voting requires viable electorates, ballot reconciliation and per-organization pin/readiness checks. TaskManager and PaymentManager need reconciliation of outstanding liabilities. PaymasterHub needs a complete EIP-4337 liquidity inventory. The wallet requires beacon adoption and an epoch-aware recovery manager. A new factory needs the authorized OrgDeployer pointer update. The Hub, Satellite, PoaManager, existing SwitchableBeacons and target protocol timelocks each have separate deployment and ownership mechanics. Base CashOutRelay uses its Base-specific UUPS script and receipt reconciliation. [Governance release and migration runbook](../../docs/audit/PROTOCOL_GOVERNANCE_RELEASE.md) · [Voting cutover](VOTING-CUTOVER.md) · [Paymaster liquidity migration](PAYMASTER_LIQUIDITY_MIGRATION.md) · [Base relay upgrade](UpgradeCashOutRelaySecurity.s.sol)
