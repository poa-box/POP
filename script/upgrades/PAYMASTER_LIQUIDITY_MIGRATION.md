# PaymasterHub liquidity migration

Run this procedure for each chain and every proxy following the PaymasterHub beacon. The preparation and verification tool performs read-only archive RPC calls and emits unsigned calldata. The council or owner executes the reviewed local calls through the chain's controller.

## Prepare the release

1. Enumerate proxies from deployment records, manager infrastructure events and a separate deployment inventory. Include unused proxies and check the ERC-1967 beacon slot on every proxy. Preserve evidence of the inventory and proxy creation blocks.
2. Drain bundler and sponsor traffic. Freeze org registration, tracked funding, withdrawals and solidarity accounting changes at cutover until verification succeeds. Reconcile historical spend, reservations and overdrafts against EntryPoint receipts before selecting the opening state. Review historical exceptions explicitly. Reconciliation inputs reflect the existing financial state, so resolve any correction requiring a separate release first.
3. Stage the reviewed implementation and libraries on each chain. Record the expected deployed implementation hash for that chain and independently review the linked library addresses and runtime hashes. Use an unused version and deterministic salt, where applicable.
4. Pin a finalized snapshot block number and hash per chain. Use two independently operated archive providers that support the finalized block tag. The tool checks finality and the pinned hash on both. Run this command once per proxy with the proxy's creation block as the start. The tool checks code appeared at the supplied start block, checks the configured manager, beacon, EntryPoint runtime and staged implementation, and compares both providers' full registration inventory and rows.

```sh
python3 script/upgrades/paymaster_liquidity_migration.py prepare \
  --rpc "$PRIMARY_ARCHIVE" --independent-rpc "$SECOND_ARCHIVE" \
  --chain "$CHAIN_ID" --proxy "$PAYMASTER_PROXY" --beacon "$PAYMASTER_BEACON" \
  --manager "$LOCAL_POA_MANAGER" --controller "$LOCAL_CONTROLLER" --manager-kind "$CONTROLLER_KIND" \
  --from-block "$PROXY_CREATION_BLOCK" --block "$SNAPSHOT_BLOCK" --block-hash "$SNAPSHOT_HASH" \
  --implementation "$REVIEWED_IMPLEMENTATION" --implementation-hash "$REVIEWED_RUNTIME_HASH" \
  --version "$RELEASE_VERSION" > "$REVIEWED_MANIFEST"
```

Use `hub` for the home-chain controller, `satellite` for the destination-chain controller and `direct` if the local PoaManager is its own upgrade target. In direct mode pass the PoaManager as both manager and controller. Compare the resulting rows with the independent inventory and historical reconciliation. Approve the manifest and its hash through release review. The upgrade payload is common to proxies on the same beacon. The activation payload is specific to each proxy.

The on-chain digest includes chain ID, proxy, EntryPoint, solidarity balance and the ordered org IDs with their deposited and spent values. Activation recomputes the digest and sums positive balances from current storage. It rejects repeated, unordered or unregistered IDs, stale financial values and insufficient backing. The manager attests that the supplied inventory includes every registered org. Historical registration logs cannot be enumerated by the contract. An omitted org stays gated until its opening claim is added from live storage through `reconcileLegacyOrg`, which requires backing for the resulting total. Treat an omission as a failed cutover and investigate the inventory before resuming traffic.

## Execute and verify the cutover

1. Simulate the reviewed calls locally from the actual authorized controller owner against the pinned state. Confirm the implementation version is unused, activation calldata and gas fit the chain's limits for every proxy, and every affected proxy reaches its expected ledger. For direct mode the owner calls the PoaManager. For hub and satellite mode the owner calls the local controller, which forwards activation through the PoaManager.
2. Fund any backing shortfall by sending ETH to `EntryPoint.depositTo(proxy)`. The manifest reports the snapshot shortfall. Confirm the current shortfall before funding. If the org inventory or financial state changes before activation, prepare and review a new snapshot. Keep traffic drained.
3. Execute the reviewed local upgrade once for each beacon and the reviewed activation once for each proxy. Where the owner supports batching, include every activation in the upgrade batch. An upgraded inactive proxy rejects sponsorship, tracked funding, registration and withdrawals until activated.
4. Run `verify` using the same snapshot arguments plus `--manifest "$REVIEWED_MANIFEST" --verify-block "$CUTOVER_BLOCK" --verify-hash "$CUTOVER_HASH"`. Use a finalized post-activation block while traffic is still drained. Verification compares both providers, checks for registrations during the cutover, checks the active beacon implementation and runtime, finds the matching activation event, and checks the active flag and aggregate backing. Retain the verification output for each proxy and resume traffic only after every check passes.

The standalone historical beacon-upgrade steps in `UpgradePaymasterSecurity`, `UpgradePaymasterGlobalRules` and the historical ZK email rollouts point to this procedure. The Access V2 register-and-wire steps require a backed, activated PaymasterHub before continuing. Set `PAYMASTER_MIGRATED_IMPLEMENTATION` to the implementation pinned in the verified manifest. Use the current release's reviewed version and implementation rather than reusing a historical release's version or deployment salt.

## CI and fixtures

Keep `test/fixtures/entrypoint-v07-runtime.hex` available at its repository-relative path when running Forge. The fixture contains runtime from the canonical v0.7 EntryPoint at `0x0000000071727De22E5E9d8BAf0edAc6f37da032` on Gnosis. Check it locally with `cast keccak "$(cat test/fixtures/entrypoint-v07-runtime.hex)"`. The expected hash is `0x8db5ff695839d655407cc8490bb7a5d82337a86a6b39c3f0258aa6c3b582fc58`. The test requires this file and verifies the hash before etching it. Runtime tests use a local Foundry EVM with no RPC or fork. Run `forge test --match-contract 'PaymasterHub(EntryPointV07|LegacyMigration)Test'` in CI.

`test/fixtures/legacy-paymaster.json` holds legacy hub creation code and linked library test runtimes from commit `fa37b3e7341c9225bdc1ab6a9ba94ee41a876c8d`. Build the archived sources with Solidity 0.8.33, via IR, Cancun, optimizer runs 1 and metadata bytecode hash disabled. Link Admin, Finance, Rule and Sponsorship libraries at addresses `0xa9011` through `0xa9014` respectively. The migration test deploys the old hub behind a beacon, registers and funds orgs via its ABI and injects a historical overdraft and backing shortfall before activating the new implementation.


## Replay the observed backing check

The committed snapshot file contains sorted organization IDs, verified reconciliation digests, proxy addresses and creation blocks, and expected shortfalls for both chains. Rebuild the candidate plan as described in the [staging runbook](PROTOCOL-SECURITY-UPGRADE.md). The fork-only script stages that plan and uses the installed controller to upgrade the actual proxy's beacon. It checks the exact activation outcome, remaining claims and deposit without adding funds. At the recorded blocks both ledgers rejected activation. Use each chain's archive RPC and set `NETWORK` to `arbitrum` or `gnosis`. For a later release, enumerate registrations again through the current freeze and compute a fresh digest. [Pinned inventory](../config/paymaster-backing-snapshots.json)

```sh
inventory=script/config/paymaster-backing-snapshots.json
ids=$(jq -r --arg n "$NETWORK" '.[$n].orgIds | "[" + join(",") + "]"' "$inventory")
digest=$(jq -r --arg n "$NETWORK" '.[$n].reconciliation' "$inventory")
block=$(jq -r --arg n "$NETWORK" '.[$n].blockNumber' "$inventory")
FOUNDRY_PROFILE=production forge script script/upgrades/RehearsePaymasterBacking.s.sol:RehearsePaymasterBacking \
  --sig 'run(string,bytes32,bytes32[],bytes32)' "$PLAN" "$PLAN_SHA256" "$ids" "$digest" \
  --fork-url "$ARCHIVE_RPC" --fork-block-number "$block"
```
