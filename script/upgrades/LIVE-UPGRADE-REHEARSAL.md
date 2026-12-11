# Live deployment and fork rehearsal

## Run the complete rehearsal

From the repository root, with Foundry, Solidity 0.8.33, Python 3.10+ and the repository submodules installed, run

```sh
python3 -B script/upgrades/rehearse_protocol_release.py
```

This is a keyless fork rehearsal of the full protocol release, including HybridVoting v15, DirectDemocracyVoting v15 and Executor v7. The voting check switches both voting beacons and their dependencies on separate Arbitrum and Gnosis forks. For the full-package staging command and the activation procedure for each component, see the [protocol release guide](PROTOCOL-SECURITY-UPGRADE.md#full-protocol-release).

This command builds the reviewed 25-candidate package or reuses matching compiler output after comparing its complete source inputs and package hash, verifies the finalized headers below, runs the individual deployment and blocker checks, then exercises the interacting chain-local changes in **one fork per chain**. The sequential path stages candidates, upgrades the Executor, switches the factory, upgrades the registry and education proxies, tests replacement of the physical authority router and its known readers, reconciles project and distribution records, models the Paymaster top-up and activation, adopts the wallet beacon, and rechecks the installed state. Voting-fleet cutover, cross-chain transport, target custody, and Base UUPS migration use their own forks and prerequisites. The public RPCs are used for reads. The Arbitrum constructor used to exercise Gnosis staging is mined on a private loopback Anvil node.

**Read the exit status before using the result.** Exit 0 means the configured checks passed for the exact snapshots. Exit 2 means the suite completed and found outstanding release conditions. Exit 1 means at least one check was inconclusive or could not run. A successful modeled remedy still leaves the original funding, authority, queue or approval condition in the report. Independent checks continue after a blocker. Each invocation prints its own `report.json` path under `.context/release-rehearsals/`. The accompanying logs and inventories identify the proposals, projects and message IDs involved. The runner takes no signing key.

The default replays the December 10 finalized snapshots, including the installed predecessor and custody checks. For a new decision, supply a newly reviewed set of finalized headers with `--pins PATH`. Each entry in the JSON object, keyed by `arbitrum`, `gnosis` and `base`, has a numeric `block` and a full `hash`. Choose a Gnosis checkpoint at or after the Arbitrum checkpoint in timestamp order. The route inventory checks source dispatches through the destination timestamp. A later deployment generation or completed handoff can require a different predecessor-specific rehearsal.

Use `ARBITRUM_ARCHIVE`, `GNOSIS_ARCHIVE` and `BASE_ARCHIVE` to select archive RPCs. Set `ARBITRUM_LOG_RPC` or `GNOSIS_LOG_RPC` when the historical log provider differs from the state provider. For receipts beyond the reviewed wallet census, supply an independently operated second provider in `ARBITRUM_INDEPENDENT_RPC` or `GNOSIS_INDEPENDENT_RPC`. A new Paymaster snapshot needs its own reconciled balances, complete organization list and digest in `PAYMASTER_BACKING_SNAPSHOTS`, using the format in [the pinned backing inventory](../config/paymaster-backing-snapshots.json). Use the network-specific `*_PAYMASTER_LOG_RPC` and `*_PAYMASTER_INDEPENDENT_RPC` settings if separate Paymaster providers are needed. Keep credentials in the environment. A prebuilt clean production output can be selected with `--build-dir PATH`; the runner compares compiler source inputs against this checkout and enforces the reviewed plan digest before using them.

An absent target, unreconciled bridge orders, legacy messages, unfinalized binding proposals or missing voter evidence are reported individually. For wallet custody, a fork can verify active on-chain credentials. Holders must establish that they still control working keys. For treasury allocations the fork calls each organization’s Executor through its configured governor. A production budget change still requires the organization’s actual decision. [Governance and Base evidence inputs](GOVERNANCE-AND-CASHOUT-GATES.md) · [Voting cutover](VOTING-CUTOVER.md) · [Paymaster reconciliation](PAYMASTER_LIQUIDITY_MIGRATION.md) · [Wallet handoff](WALLET-BEACON.md) · [Target custody](../deploy/PROTOCOL-HANDOFF.md)

The registered Poa home is Arbitrum One. Gnosis is its sole active satellite at the snapshots below. Base has a separate cash-out relay. All candidate deployments, ownership changes, votes and migrations described here ran on disposable forks. The installed Arbitrum Hub still belonged to the historical signing EOA. Its pending owner was the Poa organization's Executor, `0xB1ff2Bd0231770ccc91801aa1fae4b3226E1fE41`. Acceptance and external protocol custody each require a separate governance decision.

| December 10 default after DCP recovery | Finalized block | Block hash |
| --- | ---: | --- |
| Arbitrum One | 532173849 | `0x9d74fa27e7ef1891fd79410dee905ae28553e228a443f32b566c407cda5ee99b` |
| Gnosis | 49723754 | `0xb8c6f2da51adb40ffdc007db0c31aa6b600b03cda914483cecbb7e5f2b55716d` |
| Base | 68754341 | `0x0524695d914fbd3bd76593e3f05ff056d168a59ac5ca44880be67d1f5e58f5d1` |

At the revised default, DCP's restoration had executed. Both DCP treasuries followed their shared roots. The post-restoration treasury inventory identified six open DCP bounties totaling 280 BREAD and zero BREAD backing. The native voting operator completed the Arbitrum upgrade on a fork, preserving Poa's ability to execute with one eligible voter at 50% support. The Gnosis voting operator stopped on Test6 #40. In a separate simulation, finalizing Test6's recorded ballot under its installed governor cleared that voting gate and the Gnosis upgrade preserved DCP's two-voter policy. On the revised release, both organizations executed a test action through their actual governor and Executor at the first timestamp after a ten-minute vote. Neither organization had configured a review delay or expiry. [Voting commands and checks](VOTING-CUTOVER.md#activate-the-installed-shared-voting-roots) · [DCP restoration transaction](https://gnosis.blockscout.com/tx/0x0616eadf642bc84610c5d6f360370f954c2dcb152078210baa8149bf90ed1e60)

Across these post-restoration blocks, 31 of 44 checks passed and 13 identified outstanding production conditions. Repeating the cross-chain check once Arbitrum finality covered the Gnosis snapshot confirmed that three of 71 legacy messages still awaited delivery. All checks have a conclusive result at these blocks.

| Earlier December 10 rehearsal | Finalized block | Block hash |
| --- | ---: | --- |
| Arbitrum One | 532123266 | `0x2cdb8e9fab8a38dff5bd99010384f8867408460e9e6aa38b8db80a8e387da6be` |
| Gnosis | 49720697 | `0x197b9287d84f47ba1a35a0421776651eee0878ab9c09df71370b508fa65de5e7` |
| Base | 68681344 | `0x0e2bb9bc34eb99e69a3fd8698707bd853a85cb55e849a142654e2552177dbf83` |

The December 10 release rehearsal completed all 44 checks and returned exit 2. **31 passed, 13 were blocked and zero were inconclusive.** The 25 staging transactions passed on each chain. The Arbitrum chain-local Forge rehearsal passed. Gnosis completed the chain-local sequence and flagged Test6 proposal 40. A second Gnosis run executed that proposal through its installed governor on the fork, verified the resulting email allowlist and passed the subsequent voting and upgrade checks. The shared treasury changes preserved Decentral Park's two independent pins. The production checks still require treasury reconciliation, funding, governance and custody actions, message settlement and Base bridge evidence. [Native Forge commands](PROTOCOL-SECURITY-UPGRADE.md#full-protocol-release) · [Treasury receipts](TREASURY-REHEARSAL.md)

| November 24 snapshot | Finalized block | Block hash |
| --- | ---: | --- |
| Arbitrum One | 527215385 | `0x4b33f71b573920614056d35d002de47cec7b2f57ccb05d9185b003b134a9ffbd` |
| Gnosis | 49450110 | `0x37462b56de0e581bbc0bda4751de81afad6d57dd2f3afb8a42dad6a2fd63c7de` |
| Base | 61798041 | `0x3272f3445a03522794a5e142eb07ff8ad21c5d729261cf67c8058f3ece66e099` |

The November 24 rehearsal returned exit 2, with 30 passed, 13 blocked and zero inconclusive. Historical examples below retain their original block numbers.

## Source and deployment records

The canonical homes, controllers, registered types, linked implementations, factories and organization proxies were inventoried against the chain. The Kyoto workspace contained the historical Wave G broadcast records under `broadcast/UpgradeWaveG.s.sol/{100,42161}/run-latest.json` with 25 transactions per chain. Its source tree matched merged main. The deployed Executor v6 and its historical CREATE3 staging and local upgrade routes reproduced from merged history. The candidate v7 comes from the edited workspace.

Three historical build details matter when checking signatures or generating a release manifest.

| Component | Reproducible source and settings |
| --- | --- |
| EligibilityModule on Arbitrum and Gnosis | Merged commit `820dd76b135af3fdee2ca49bd26146d0821c0212`, 200 optimizer runs |
| MembershipAuthoritySeed on both chains | Merged commit `fa37b3e7341c9225bdc1ab6a9ba94ee41a876c8d`, 200 runs, compile the seed and UniversalAccountRegistry together and substitute the deployed library address |
| UniversalAccountRegistry | Same merged commit and deployment address on both chains. Arbitrum used a matching build at 100 optimizer runs, Gnosis at 200. Their deployed code hashes differ. |
| Base CashOutRelay implementation | Same merged commit, 200 runs, with the deployed UUPS implementation address in its immutable references |

Set `SOLC` to the local Solidity 0.8.33 compiler. The following verifier checks pinned block hashes and compares full deployed bytes. The linked implementation and proxy inventory needs separate verification for a future release. [Historical runtime verifier](verify_historical_runtimes.py) · [Historical Wave G procedure](../accessv2/WAVE-G.md)

```sh
python3 -B script/upgrades/verify_historical_runtimes.py arbitrum --solc "$SOLC" --rpc "$ARBITRUM_ARCHIVE"
python3 -B script/upgrades/verify_historical_runtimes.py gnosis --solc "$SOLC" --rpc "$GNOSIS_ARCHIVE"
python3 -B script/upgrades/verify_historical_runtimes.py base --solc "$SOLC" --rpc "$BASE_ARCHIVE"
```

## Executor and module deployment

The 25-candidate production plan includes the Executor, voting, authority, treasury and wallet components, the GovernanceFactory and required libraries. Both chains simulated the transactions from the original CREATE3 owner. The Executor v6 → v7 rehearsal reached one Arbitrum proxy and nine Gnosis proxies. On the Arbitrum fork two existing voters passed proposal 7 through the installed Hybrid governor. The test observed the expected event and the Executor-only change to the organization's participation token name. The ballot used the installed governor's legacy configuration. [Stage, prepare and verify the Executor](PROTOCOL-SECURITY-UPGRADE.md) · [End-to-end ballot](SimArbitrumExecutorBallot.s.sol)

```sh
export FOUNDRY_PROFILE=production
forge script script/upgrades/SimArbitrumExecutorBallot.s.sol:SimArbitrumExecutorBallot \
  --fork-url "$ARBITRUM_ARCHIVE" --fork-block-number 527215385
```

| Activation | Pinned-state result and required action |
| --- | --- |
| Hybrid and direct governance | Wave G retired six Gnosis organizations with zero authorities. Preserve that state. The December 10 check found 11 unfinalized Test6 binding proposals. Ten closed without voting power (31–39 and 41). Proposal 40 had a winning action and finalized successfully on a v14 fork. Resolve its disposition through Test6 before changing the shared voting roots. Validate each surviving governor’s electorate. [Voting cutover](VOTING-CUTOVER.md) |
| OrgRegistry, EducationHub and AuthorityRouter | Registry and EducationHub root updates reached the physical registry and all ten registered education proxies. The installed authority-router singleton on each chain uses a direct ERC-1967 proxy and exposes no in-place UUPS upgrade. Changing the root alone leaves that singleton on v1. The fork replaced it, rebound one Arbitrum domain and three Gnosis domains, preserved the unbound domains, and switched the registry and Paymaster readers. Inventory any other readers and obtain the required governance decisions before retiring the old address. [Registry and router migration](REGISTRY-MODULES.md) |
| Task and payment treasuries | On Arbitrum the fork preserved 15 tasks and zero distributions. Two project commitments total 7.911 USDC. On Gnosis the shared upgrade reconciled 656 tasks and five distributions across eight organizations on December 10. Decentral Park had independently pinned both its TaskManager and its PaymentManager. The two proxies transferred a total of 380 BREAD to the same address on December 9. Confirm the authority for the transfers and reconcile the organization's outstanding obligations. [Treasury rehearsal and receipts](TREASURY-REHEARSAL.md) |
| PaymasterHub v21 | On each fork the exact candidate and real local controller rejected activation with `InsufficientFunds()`. The Arbitrum shortfall was 5,689,291,331,510 wei from one organization and the Gnosis shortfall was 221,373,064,875,000,000 wei from nine. Freeze traffic and reconcile and fund current claims before a beacon switch. An inactive upgraded Paymaster rejects sponsoring traffic. [Paymaster migration](PAYMASTER_LIQUIDITY_MIGRATION.md) |
| Base cash-out relay | The UUPS owner upgrade preserved the live namespaced state on the fork. The snapshot had zero held USDC, failed amount and deposit nonce. Legacy CCTP configuration still points to the TokenMessenger. Reconcile source orders and destination receipts, run the attested upgrade and then the separate `CorrectBaseCctpV1Transmitter` procedure before using the CCTP route. Funded bridge activation needs its own provider evidence. [Relay upgrade](UpgradeCashOutRelaySecurity.s.sol) · [Transmitter correction](../cashout/DeployCashOutRelay.s.sol) |
| OrgDeployer and GovernanceFactory | The controller-mediated fork switch verified the new factory pointer and preserved the other OrgDeployer state on both chains. A fresh Arbitrum organization passed a two-member ballot through its own statically pinned governor and Executor after the six shared dependency roots were restored. Arbitrum requires OrgRegistry v4 for this static bootstrap. [Factory rehearsal](RehearseGovernanceFactory.s.sol) · [Fresh organization and ballot](SimArbitrumFreshOrganization.s.sol) |
| Passkey wallets | The original wallet beacons moved on the forks to a dedicated recovery-aware manager controlled through each existing controller. All five Arbitrum factory wallets and 32 Gnosis factory wallets followed the v4 and fallback epochs. All 37 wallets had an active credential on-chain but none had a configured guardian quorum. Confirm working credentials with holders before release. [Wallet beacon handoff](WALLET-BEACON.md) |
| External protocol custody | Verify the specific target, existing owner or role admins, independent guardian and voter control. A successful Poa ballot proves the known governance path on its fork. Each target needs its own timelock and end-to-end rehearsal through its actual admin entry point. [Protocol handoff](../deploy/PROTOCOL-HANDOFF.md) |

```sh
forge script script/upgrades/UpgradeCashOutRelaySecurity.s.sol:RehearseBaseRelayStorage \
  --fork-url "$BASE_ARCHIVE" --fork-block-number 61798041
```

The complete runner rehearses the fresh organization at the selected Arbitrum block. An earlier standalone rehearsal also passed at finalized Arbitrum block 527221034, hash `0xf262adcfee0032df18a841cea947c25bbe0d2ab5abe0215ee379d7d52ace8d1b`. Its three test seats represent newly created fork members. Key control and consent for a production organization need independent confirmation.

## Arbitrum to Gnosis wrapper replacement

The installed Hub and Satellite are constructor deployments. Their immutable manager and mailbox bindings point to the existing infrastructure. Stage the replacements by direct creation from their existing owner. A CREATE3 helper would change the constructor's initial owner. The Arbitrum and Gnosis stage entry points were exercised independently, with a locally mined Arbitrum candidate supplied to the Gnosis rehearsal. The existing managers stay in use. The legacy wrappers each held zero native balance at these snapshots. [Staging and cutover scripts](UpgradeProtocolRoute.s.sol)

```sh
export ROUTE_HOME_RPC="$ARBITRUM_ARCHIVE" ROUTE_REMOTE_RPC="$GNOSIS_ARCHIVE"
export ROUTE_HOME_BLOCK=527215385 ROUTE_REMOTE_BLOCK=49450110
route=script/upgrades/UpgradeProtocolRoute.s.sol
forge script "$route:RehearseProtocolRoute"
forge script "$route:StageProtocolRoute" --fork-url "$ROUTE_HOME_RPC" --fork-block-number "$ROUTE_HOME_BLOCK"
```

For Gnosis staging, set `ROUTE_NEW_HOME` to the deployed home candidate and `ROUTE_HOME_BLOCK` to a finalized block containing it. The script reads its bytecode, owner, configuration and constructor immutables before producing the remote constructor transaction. An independent rehearsal of that transaction uses the following command.

```sh
forge script "$route:StageProtocolRoute" --fork-url "$ROUTE_REMOTE_RPC" --fork-block-number "$ROUTE_REMOTE_BLOCK"
```

When staging is authorized, Forge uses the existing release signer on `--broadcast`. Before retrying a constructor, read its successful creation receipt from `broadcast/UpgradeProtocolRoute.s.sol/42161/run-latest.json` or `broadcast/UpgradeProtocolRoute.s.sol/100/run-latest.json`, check the mined `contractAddress`, and export it as `ROUTE_NEW_HOME` or `ROUTE_NEW_REMOTE` respectively. With that address the script verifies and reuses the deployment. An unset address requests a new deployment.

On local forks the ceremony paused the old home and receiver, transferred custody of each existing PoaManager to its new wrapper, registered the new receiver and preserved the home Executor nomination. A benign reviewed command was dispatched through the actual source mailbox. The rehearsal checked its digest, passed the exact bytes through the destination's mailbox interface using local impersonation, then verified the applied sequence. Only a destination receipt on the real network can establish relayer and ISM delivery.

**The live route cannot pass the queue check at these snapshots.** Of 71 dispatches, 68 had matching successful destination receipts. Gnosis still reported three undelivered IDs. The original QuickJoin v2 and OrgDeployer v2 candidates had no Gnosis code at the pinned block. ZkEmailInvites already had a registered type. Replaying these messages to clear a counter could change or conflict with current state. The prepared retirement procedure verifies these exact three commands, preserves all three active implementations and permanently seals the disconnected receiver. [Retirement commands](LEGACY-ROUTE-RETIREMENT.md)

From the repository root, inspect those original dispatches and the current Gnosis mailbox and registry with Forge. This check needs RPC reads on both chains. It sends no transactions.

```sh
export FOUNDRY_PROFILE=production
ROUTE_REMOTE_RPC=https://gnosis-rpc.publicnode.com forge script \
  script/upgrades/UpgradeProtocolRoute.s.sol:ReviewLegacyRouteMessages --rpc-url arbitrum
```

A second check at finalized Gnosis block 49724716 confirmed the following commands were still undelivered. The existing manager and the receiving mailbox are separate contracts. A module can already exist on Gnosis while the old message remains undelivered.

| Old command | Destination state at the check | Original dispatch |
| --- | --- | --- |
| Upgrade QuickJoin to v2 | The requested implementation address had no code and the v2 version had no registry entry. | [Arbitrum transaction](https://arbiscan.io/tx/0xc61f1bb0b3c1817980f33409f1de05f82b8ce58dca211c3100a944da7defc9f7) |
| Upgrade OrgDeployer to v2 | The requested implementation address had no code and the v2 version had no registry entry. | [Arbitrum transaction](https://arbiscan.io/tx/0x230bdd44c9ba0731fff437a0b6edb4006273a38631e1cadd086c7c6b173e0bd4) |
| Register ZkEmailInvites | The module already had a beacon. The registered v1 matched the requested address, and the current implementation was a later version. | [Arbitrum transaction](https://arbiscan.io/tx/0xc4a02e6fbaa16c566fc988131e1dc86638ea3e481356e5a171758a10557dd16e) |

To check a freeze, pause new dispatches on the legacy home through its actual owner, verify that the pause is finalized and keep the legacy receiver available during reconciliation. Set `ROUTE_HOME_LOG_RPC` to an Arbitrum provider with complete historical logs. The home state RPC may use a separate archive provider. Supply independently verified, finalized hashes for both chains. The destination timestamp must be at least the source timestamp. The verifier extends the source scan through that time, checks DispatchId pairings and destination deliveries, and writes an inventory. Exit status 2 identifies unresolved dispatches. An RPC error or an incomplete check returns 1. Require a successful fresh invocation for release preparation.

```sh
queue=script/config/protocol-legacy-queue.json
python3 -B script/upgrades/verify_legacy_route_queue.py \
  --arbitrum-rpc "$ROUTE_HOME_LOG_RPC" --arbitrum-state-rpc "$ROUTE_HOME_RPC" --gnosis-rpc "$ROUTE_REMOTE_RPC" \
  --arbitrum-block "$ROUTE_HOME_BLOCK" --arbitrum-block-hash "$ARBITRUM_BLOCK_HASH" \
  --gnosis-block "$ROUTE_REMOTE_BLOCK" --gnosis-block-hash "$GNOSIS_BLOCK_HASH" --output "$queue"
```

After a successful freeze and full delivery, review the inventory and its SHA-256. Supply both actually staged addresses as `ROUTE_NEW_HOME` and `ROUTE_NEW_REMOTE`. The preparation entry point checks the report, snapshot hashes, live pause, delivered IDs, both candidates, manager ownership and existing nomination. It simulates the calls and returns unsigned, chain-labelled calldata. Staging and rehearsing with hypothetical addresses cannot produce a signing package.

```sh
forge script "$route:PrepareProtocolRoute" --sig 'run(string,bytes32)' "$queue" "$REVIEWED_QUEUE_SHA256"
```

The six returned calls are unsigned and span two chains. Each needs its own submission and successful receipt in the indicated order. The 68-of-71 delivery inventory cannot produce a production signing package.

The calls repeat the home pause, pause the Gnosis receiver, transfer the Gnosis manager, register the new receiver, reproduce the Poa Executor nomination and transfer the home manager last. Separate chains cannot switch atomically. Verify each successful receipt before the next dependent call. If interrupted, keep both routes quiescent and inventory completed steps before preparing a continuation. Recheck the final root owners, both manager pointers, receiver identity, legacy balances, pending owners and the new destination receipt before using the route for a protocol change.
