# Retire the three superseded Arbitrum → Gnosis commands

This procedure moves the two canonical managers to their replacement wrappers and permanently disables the old Gnosis receiver. It preserves the installed module implementations, registry entries and Hyperlane delivery records. It gives the replacement Arbitrum Hub a pending nomination for Poa’s Executor. Its subsequent governance handoff has a separate ballot and timelock. [Successor Hub handoff](../deploy/PROTOCOL-HANDOFF.md#after-the-reviewed-route-migration)

## What is being retired

| Original command | Gnosis evidence | Transactions |
| --- | --- | --- |
| Upgrade QuickJoin to v2 | The requested address has no code. The physical beacon and latest registry entry point to v10. | [Dispatch](https://arbiscan.io/tx/0xc61f1bb0b3c1817980f33409f1de05f82b8ce58dca211c3100a944da7defc9f7) · [Gnosis v10](https://gnosis.blockscout.com/tx/0x2a291463ff452909fd241ffc4c7202ac662484b10cfda4cb58fbc387bc159744) |
| Upgrade OrgDeployer to v2 | The requested address has no code. The physical beacon and latest registry entry point to v21. | [Dispatch](https://arbiscan.io/tx/0x230bdd44c9ba0731fff437a0b6edb4006273a38631e1cadd086c7c6b173e0bd4) · [Gnosis v21](https://gnosis.blockscout.com/tx/0x4cdb6e872c8bee62f7cf5796ccb3ad710ae9eb1556a9e7d2cafc840eb193f20b) |
| Register ZkEmailInvites | The v1 registration matches the exact requested address. The existing beacon now points to registered version `v-zkemail-5`. | [Dispatch](https://arbiscan.io/tx/0xc4a02e6fbaa16c566fc988131e1dc86638ea3e481356e5a171758a10557dd16e) · [Gnosis registration](https://gnosis.blockscout.com/tx/0xe355f2c8186a767c8485c3847c6b35f9e80152d6bef095a716b0d3a752c71e34) · [Gnosis upgrade](https://gnosis.blockscout.com/tx/0x4fb7f0be051d252f12968d54247924cba69a586d9c0c64338cdff308b46f4e49) |

The pre-freeze inventory at finalized Arbitrum block 532201507 and Gnosis block 49725160 verified 68 destination receipts out of 71 dispatches. The retirement path checks the three exceptions by ID, their original commands, and the live Gnosis state. A new undelivered command or a changed destination requires review. The standard fully delivered release path continues to require zero pending messages.

## 1. Verify voting and review the original dispatches

Use one shell at the repository root for these phases. Forge reads the usual release signer from the existing environment on explicit broadcasts. The inventory helper is read-only. The commands below use macOS `shasum`, `jq`, an Arbitrum RPC with historical log access and two state RPCs with archive and finalized-block support.

```sh
export FOUNDRY_PROFILE=production
export ROUTE_HOME_RPC=${ARBITRUM_ARCHIVE:-https://arbitrum.gateway.tenderly.co}
export ROUTE_REMOTE_RPC=${GNOSIS_ARCHIVE:-https://gnosis.gateway.tenderly.co}
export ROUTE_HOME_LOG_RPC=${ROUTE_HOME_LOG_RPC:-https://arb1.arbitrum.io/rpc}
ROUTE=script/upgrades/UpgradeProtocolRoute.s.sol
RETIRE=script/upgrades/RetireLegacyRoute.s.sol:RetireLegacyRoute
VOTE=script/upgrades/ActivateProtocolVoting.s.sol:ActivateVotingGnosisWithTest6Reproposal

forge script "$VOTE" --sig 'verify()' --rpc-url https://gnosis-rpc.publicnode.com --compute-units-per-second 100 &&
forge script "${ROUTE}:ReviewLegacyRouteMessages" --rpc-url "$ROUTE_HOME_LOG_RPC"
```

The Gnosis voting release completed at block 49725380. Run the read-only verification above before freezing its controller. [Voting commands and safe retries](VOTING-CUTOVER.md#finish-the-gnosis-voting-release)

## 2. Stage the two wrappers and the permanent receiver seal

Before retrying either constructor, recover its successful **public** creation receipt and export its address. The script validates and reuses the address when set. An unset address requests a fresh deployment. Never copy a simulated address from a fork. Review each constructor receipt, and wait until the home creation is finalized before staging the remote wrapper.

```sh
forge script "${ROUTE}:StageProtocolRoute" --rpc-url "$ROUTE_HOME_RPC" --broadcast --slow
```

```sh
export ROUTE_NEW_HOME=$(jq -er '.receipts[] | select(.status=="0x1" and .contractAddress!=null) | .contractAddress' \
  broadcast/UpgradeProtocolRoute.s.sol/42161/run-latest.json)
export ROUTE_HOME_BLOCK=$(cast block finalized --field number --rpc-url "$ROUTE_HOME_RPC")
forge script "${ROUTE}:StageProtocolRoute" --rpc-url "$ROUTE_REMOTE_RPC" --broadcast --slow
```

```sh
export ROUTE_NEW_REMOTE=$(jq -er '.receipts[] | select(.status=="0x1" and .contractAddress!=null) | .contractAddress' \
  broadcast/UpgradeProtocolRoute.s.sol/100/run-latest.json)
forge script "$RETIRE" --sig 'stageSeal()' --rpc-url "$ROUTE_REMOTE_RPC" --broadcast --slow
```

The seal is a standalone Gnosis contract bound to the successor Satellite by its deterministic deployment address. Its only call accepts ownership of the specific paused legacy receiver once the canonical Gnosis manager has moved to the staged successor. It has no way to unpause the receiver or give its ownership back.

## 3. Freeze the legacy route and inventory it at finality

Freeze outbound dispatches first. Once that transaction is finalized on Arbitrum, freeze the old receiver. Pause and finality refer to different events. A mined receipt can precede the finalized block. Both old endpoints must remain paused through the rest of the migration.

```sh
forge script "$RETIRE" --sig 'freezeHome()' --rpc-url "$ROUTE_HOME_RPC" --broadcast --slow
# After the home pause is finalized:
forge script "$RETIRE" --sig 'freezeRemote()' --rpc-url "$ROUTE_REMOTE_RPC" --broadcast --slow
```

After both freezes are finalized, generate the inventory. Use a new file in the Forge-readable config directory and keep it with the receipts through verification. The checker scans source dispatches, verifies all other deliveries, and records the three undelivered IDs. Its retirement mode chooses finalized blocks with matching time coverage. If the frozen snapshots are not yet available, wait for finality and rerun before continuing.

```sh
QUEUE=script/config/protocol-legacy-retirement.json
python3 -B script/upgrades/verify_legacy_route_queue.py --retire-reviewed-three \
  --arbitrum-rpc "$ROUTE_HOME_LOG_RPC" --arbitrum-state-rpc "$ROUTE_HOME_RPC" \
  --gnosis-rpc "$ROUTE_REMOTE_RPC" --output "$QUEUE" &&
jq '{sourceBlock, destinationBlock, drained, pendingIds}' "$QUEUE"
```

Review the pending IDs against the dispatches above. The output must still show `drained: false`. Use the file and its digest unchanged for the following phases. An interrupted inventory run invalidates its output. If any other command is undelivered, stop with the old managers still in place. Review that command and its intended destination effect. If an approved delivery needs the old receiver, the incumbent can reopen it while the source stays frozen, then freeze it again and generate a fresh inventory. Once manager transfer begins, keep both legacy endpoints frozen.

```sh
export ROUTE_HOME_BLOCK=$(jq -er '.sourceBlock' "$QUEUE")
export ROUTE_REMOTE_BLOCK=$(jq -er '.destinationBlock' "$QUEUE")
DIGEST=0x$(shasum -a 256 "$QUEUE" | awk '{print $1}')
forge script "${ROUTE}:PrepareProtocolRouteWithThreeRetirements" \
  --sig 'run(string,bytes32)' "$QUEUE" "$DIGEST"
```

## 4. Move the Gnosis manager, then permanently seal the old receiver

```sh
forge script "$RETIRE" --sig 'cutoverRemote(string,bytes32)' "$QUEUE" "$DIGEST" \
  --rpc-url "$ROUTE_REMOTE_RPC" --broadcast --slow
```

**Irreversible step.** Once the manager transfer is finalized, the following command nominates the seal and completes its acceptance. As soon as the nomination is mined, anyone can call the seal to complete it when its checks pass. From then on, the old receiver can never unpause. Its three undelivered commands can no longer execute, even if a future owner mistakenly returns manager custody to it. The replacement Satellite’s local admin remains the release wallet.

```sh
forge script "$RETIRE" --sig 'sealRemote(string,bytes32)' "$QUEUE" "$DIGEST" \
  --rpc-url "$ROUTE_REMOTE_RPC" --broadcast --slow
```

## 5. Move the Arbitrum manager and verify both networks

After the Gnosis seal is finalized, register the successor receiver, nominate the Poa Executor on the successor Hub and transfer the Arbitrum manager. Run the read-only verification once the Arbitrum manager transfer is finalized. Each phase checks already-mined state on retry. If a phase stops, keep the route frozen, let pending transactions settle, and rerun the same phase with the same inventory, addresses and digest.

```sh
forge script "$RETIRE" --sig 'cutoverHome(string,bytes32)' "$QUEUE" "$DIGEST" \
  --rpc-url "$ROUTE_HOME_RPC" --broadcast --slow
# After Arbitrum finalizes:
forge script "$RETIRE" --sig 'verify(string,bytes32)' "$QUEUE" "$DIGEST" --rpc-url "$ROUTE_HOME_RPC"
```

Verify the destination receipt and state for the first real command on the new route. The fork rehearsal exercises the new message format through the mailbox boundary. Relay delivery on the public network requires its own receipt. After retirement verification, use the separate [Poa custody commands](../deploy/PROTOCOL-HANDOFF.md#after-the-reviewed-route-migration).
