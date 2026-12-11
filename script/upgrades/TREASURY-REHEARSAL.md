# Arbitrum and Gnosis treasury migration rehearsal

On December 10, DCP executed proposal #17 and returned both local treasury beacons to their shared Gnosis roots. The prior static exceptions in the historical inventory below ended at that transaction. At block 49,723,753 the TaskManager had six outstanding bounties totaling 280 BREAD (80, 100 and 100 across projects 2, 3 and 4) and zero BREAD available. PaymentManager held zero BREAD and had zero distributions. DCP needs a decision on those obligations before activating the treasury migration. [DCP restoration receipt](https://gnosis.blockscout.com/tx/0x0616eadf642bc84610c5d6f360370f954c2dcb152078210baa8149bf90ed1e60)

## December 10 Gnosis deployment

Decentral Park’s TaskManager and PaymentManager followed the protocol roots in November. On December 10 both organization-controlled beacons were in static mode, pointing to `0x5d9d1ce4e8efFa3aA2035De4855F025582EE9afa`. This local implementation does not expose the shared TaskManager’s historical accounting view or the PaymentManager distribution counter. Keep both pins under Decentral Park’s control and reconcile the organization's own records. The shared upgrade cannot settle those obligations.

The implementation's deployed bytecode hashes to `0x9cd159a81866714dd9dfced36dc3e8e933e4580ab953eb91055211c11e626bf4`. The December 10 review found no matching runtime in this workspace or its five sibling Conductor workspaces, and no matching address, runtime or hash in the source and deployment records checked across local Git refs. The Gnosis registry census resolved 95 organization module beacons. Only these two used this implementation.

## Rehearse the shared upgrade

Use a separate archive fork for each chain and a production build whose source, libraries, and predecessor bytecode have already been reviewed. The rehearsal supports the installed TaskManager v9 and PaymentManager v4 runtime hashes. It verifies the controller’s runtime and ownership of the chain’s PoaManager, then uses the same reviewed CREATE3 entries as the release staging script.

1. Generate the candidate plan with `prepare_candidate_staging.py`. Include TaskManager and PaymentManager with a free registry version and CREATE3 slot on both chains. Record the SHA-256 of the exact JSON bytes.
2. Set `ARCHIVE_RPC` to the archive endpoint for the chain under review. Pin a finalized block number and independently confirm its hash. Read `getOrgIds()` from that chain’s OrgRegistry at the pinned block. Set `BEGIN` to the first organization index and `END` to the exclusive end index. Disjoint ranges may be used to cover the entire inventory.
3. Run the simulation against that chain’s pinned state. The script stages the two treasury implementations, calls the installed controller as its existing owner, and runs the permissionless per-proxy migrations in local EVM state. Arbitrum uses the Hub’s `upgradeBeaconLocal`. Gnosis uses the Satellite’s `upgradeBeaconDirect`.

```sh
FOUNDRY_PROFILE=production forge script \
  script/upgrades/RehearseTreasuryUpgrade.s.sol:RehearseTreasuryUpgrade \
  --sig 'run(string,bytes32,uint256,uint256)' "$PLAN" "$PLAN_SHA256" "$BEGIN" "$END" \
  --fork-url "$ARCHIVE_RPC" --fork-block-number "$PINNED_BLOCK"
```

The combined release check uses `runAll(string,bytes32)` to inventory every registered organization without an operator-specified range. For each funded legacy project commitment it preserves the existing cap and models both governance actions in one batch. The actual configured governor calls its Executor on the fork to reconfirm the bounty cap and allocate the committed balance. All fundable projects on one proxy share a single disposable branch. The rehearsal checks every project and aggregate token allocation together, then restores and checks their starting values. The script reports the independent counts of commitments and deficits so a partial or repeated result cannot clear the gate. The release report retains the outstanding governance action and reports any per-asset backing deficit. The modeled batch uses only funds present on the fork.

Review the task count, distribution count and each outstanding reserve or funding shortfall printed by the simulation. The script checks the physical beacon, registry version, historical task and distribution records, balances for assets with outstanding records, and post-reconciliation totals. It repeats distribution reconciliation to check idempotence. Previously finalized distributions keep their original claim and finalization records. For a live rollout, use separate bounded `reconcileBountyReserves(32)` transactions until the proxy reports reconciliation complete. Each project with an outstanding bounty needs its budget confirmed and its backing explicitly allocated by the organization's executor before rewards can resume. The fork rehearsal preserves the organization's existing approvals and balances.

## Verified fork results

At the December 10 Gnosis checkpoint (49,720,697), eight TaskManager proxies and eight PaymentManager proxies followed the shared upgrades. The rehearsal reconciled 656 tasks and five distributions on those proxies. Decentral Park's two treasury proxies used separate static pins. The fork verified their physical beacons, owners, implementation runtimes and observed balances before and after the shared changes. It excluded them from the migrated counts. The `gnosis-treasury-static-pin` check keeps their production status blocked. Their present liabilities and any other assets they hold require independent reconciliation.

Decentral Park's HybridVoting proposal 13, titled “BREAD drain via pin,” executed on December 9, 2026 at 13:09:20 UTC (08:09:20 EST), Gnosis block 49,700,139. Its Executor recorded two successful calls. Both organization beacons changed from mirror to static. In the next two blocks, 280 BREAD left TaskManager and 100 BREAD left PaymentManager. The same address created the proposal, cast the only recorded vote, finalized it and received both transfers. Each treasury showed zero BREAD and zero native currency at the December 10 checkpoint. The receipts establish how the change passed on-chain. Confirm the organizational mandate with Decentral Park. [Proposal creation](https://gnosis.blockscout.com/tx/0x973bff600bce38d94eab1a5b5d1c8be5905d0da3b16f4b94324d7196843fd036) · [Pin transaction](https://gnosis.blockscout.com/tx/0x123cb672173af8e8b15dc464f10e8a527be33901f01bd9faa22179f8811339b8) · [TaskManager transfer](https://gnosis.blockscout.com/tx/0x51a177392fa5efa450051d7f66e3c51a6d4f660975de82d5f8ff77d4aaeece18) · [PaymentManager transfer](https://gnosis.blockscout.com/tx/0x1018d3a3a19951dd9564704ca1a32f77500d97ec0db53b2358c8f28692726ad0)

A separate restoration rehearsal at block 49,721,068 returned only Decentral Park's TaskManager to its original shared Gnosis beacon, then serving v9. The installed governor and Executor executed the affirmative option on the fork. The rejection option kept the static pin. Projecting the standard accounting views at that block reproduced the 15 historical task records, including six open bounties totaling 280 BREAD. Returning to mirror mode leaves those bounties unfunded and permits future changes by the existing beacon owner.

### November baseline

Both runs used candidate plan SHA-256 `22ecf0cba04e588775b0c7ec7a59061df7a1b8a623dd2074f4db7d86e1c6fd42`, TaskManager v10 and PaymentManager v5. They covered every registered organization at the pinned blocks.

| Chain | Finalized block and hash | Organizations | Tasks | Distributions | Bounty commitments requiring project allocations |
| --- | --- | ---: | ---: | ---: | --- |
| Arbitrum | 527215385 · `0x4b33f71b573920614056d35d002de47cec7b2f57ccb05d9185b003b134a9ffbd` | 1 | 15 | 0 | 7.911 USDC across three tasks. Project 1 requires 2.911 and project 2 requires 5. The TaskManager held 15 USDC. |
| Gnosis | 49450110 · `0x37462b56de0e581bbc0bda4751de81afad6d57dd2f3afb8a42dad6a2fd63c7de` | 9 | 671 | 5 | 280 BREAD across six tasks and three projects, in amounts of 100, 80 and 100. The three active distributions had zero unclaimed balance. |
