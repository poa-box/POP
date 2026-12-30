# Passkey wallet beacon migration

The production PoaManagers on Arbitrum and Gnosis are standalone contracts. Each owns a registry shared by 21 contract types. The wallet transition keeps that registry under the installed core and transfers the original wallet beacon into a dedicated epoch-aware PoaManager portfolio. The existing Hub or Satellite controls that portfolio through the installed core's administrative call. The original beacon is embedded in every deployed wallet proxy and in the factory's counterfactual addresses.

## Reproduce the fork

Pin a finalized block and independently confirm its hash. Read the installed core's `InfrastructureDeployed` receipt, the universal account registry's `passkeyFactory()`, and the original factory's `accountBeacon()`. From the factory's creation block through the pin, collect every `AccountCreated(address,bytes32,address)` log in inclusive chunks. Decode the account from indexed topic 1. Sort the addresses numerically, remove duplicates, and compare the list and receipts with an independent archive. A nonempty subset exercises only those named wallets.

| Chain | Pinned block | Factory | Original wallet beacon | Observed factory wallets |
| --- | ---: | --- | --- | ---: |
| Arbitrum One | 527215385 | `0xbd3DE10FD95F398e8a02c98c4026d6f5661CdbE5` | `0xBF54737C86bd3C17a502447e736fc49741fe02a0` | 5 |
| Gnosis | 49450110 | `0x6B5E116688A0903a80d9eb9E0CbBDbd3aD3ce025` | `0x2AED32b1f3D297669aB547beafdC58F67FA0DE8c` | 32 |

Generate the production candidate plan and independently review its SHA-256 digest. Pass the path, digest, and array of observed accounts to the fork-only rehearsal. [Candidate staging](PROTOCOL-SECURITY-UPGRADE.md)

```sh
FOUNDRY_PROFILE=production forge script \
  script/upgrades/RehearseWalletBeacon.s.sol:RehearseWalletBeacon \
  --sig 'run(string,bytes32,address[])' "$PLAN" "$DIGEST" "$WALLETS" \
  --fork-url "$ARCHIVE_RPC" --fork-block-number "$BLOCK" -vv
```

At the pinned blocks, the chain's P-256 precompile returned one for the positive NIST vector used by `P256Verifier.isPrecompileAvailable()` and rejected the same signature over a different digest. All 37 accounts had at least one credential marked active, none had a positive threshold supported by its guardian set, and every stored delay was within the new bounds. No approval, initiation, completion or cancellation events occurred on the enumerated factory wallets between deployment and the pin. Recheck those events, compare each active credential, guardian set, threshold and effective delay immediately before scheduling. Existing credential possession requires confirmation by its holder.

## Authorized release sequence

1. Record the current controller, its owner, the shared core and registry owners, canonical wallet and factory beacons, account-registry proxy and implementation hashes. Confirm every factory wallet references that beacon. Stage the reviewed primary wallet, recovery-aware fallback and universal account registry candidate. Verify all three runtime hashes at their actual addresses. The wallet runtime contains its deployment address as an immutable.
2. Deploy the reviewed epoch-aware PoaManager with a zero registry constructor argument. Verify its production runtime hash is `0xe8332878b422e1f3f0cb8fb40e93f7d71829fa5399b143688eb41174cdf17c0e`. Under its initial owner, call `addContractType("ImplementationRegistry", installedRegistryImplementation)`, then deploy a BeaconProxy for that new registry beacon with `initialize(newManager)` in its constructor. Call `updateImplRegistry(newRegistry)` and register the registry implementation at `v1` through the new manager's `adminCall`. Confirm the new registry's owner and latest implementation. Leave the new manager's wallet type empty for adoption.
3. Transfer the new manager's ownership to the **installed local PoaManager core**. Through the existing local Hub or Satellite's `adminCall(newManager, ...)`, approve the reviewed fallback runtime. Independently verify the approval and ownership. For each subsequent upgrade of the dedicated registry, use the epoch manager's registered upgrade path.
4. Coordinate the relayer release for current active credentials, request IDs and policy versions. Through the installed Hub's `upgradeBeaconLocal` or Satellite's `upgradeBeaconDirect`, install the universal account registry candidate and then install the primary wallet on the original wallet beacon. Verify both version records in the existing registry. Recovery is temporarily disabled for existing wallets while the original beacon has a legacy owner.
5. Through the same controller's `adminCall`, call `transferOwnership(newManager)` on the original wallet beacon and then `adoptWalletBeacon(originalBeacon, primaryWallet, primaryRuntimeHash, freshVersion)` on the new manager. This transfer governs every existing wallet and the manager subsequently blocks arbitrary calls to the adopted beacon. Validate the complete sequence on the fresh fork before the authorized owner submits it. Use the existing, fully initialized manager from steps 2–3.
6. Verify the new wallet manager owns the original beacon, both manager resolution paths reach the primary, both registry latest pointers agree, and `walletRecoveryEpoch(originalBeacon)` returns the expected format and a nonzero epoch. Verify each existing wallet keeps its credential records, guardians, threshold and its delay subject to the new one-day minimum and one-year maximum. Verify its policy embeds the new epoch and its current pending-request list is empty. Legacy recovery consent must be gathered again. The shared registry continues to serve the rest of the protocol.
7. To roll back, route `upgradeBeacon("PasskeyAccount", reviewedFallback, freshVersion)` to the dedicated manager through the existing controller. From the same controller, record the fallback in the **shared** registry with the identical version and latest flag. Confirm both registries and the original beacon select the same fallback and every existing wallet sees a strictly newer epoch. Future wallet releases use this same two-registry process. The primary and fallback use separate address-specific runtime hashes.

The rehearsal executes the authorized operations using fork impersonation, checks actual wallet state after adoption and after a fallback installation, and discards the fallback branch using a local fork snapshot. A live release uses its own deployment addresses, fresh state and owner authorization.
