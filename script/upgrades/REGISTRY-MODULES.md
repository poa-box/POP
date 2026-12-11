# OrgRegistry, EducationHub and AuthorityRouter cutover

Run the combined release rehearsal against the selected Arbitrum and Gnosis snapshots. The `registry-and-modules` step stages the three candidates and switches OrgRegistry v2 → v4, EducationHub v5 → v6 and AuthorityRouter v1 → v2 through the installed local controllers. It checks predecessor hashes, implementation versions, the physical registry and EducationHub proxy beacons, module records and membership pointers before and after. EducationHub’s new creator reward cap starts at zero. Before enabling positive creator-set rewards, install the compatible ParticipationToken, verify its delegated issuance limit, and have the organization's Executor approve the intended EducationHub cap.

## Existing router singleton

Both existing singletons are plain ERC1967 proxies at `0x9591d1e139dcFBe0BA12D6477b85D1035a2417F1`. Their implementation is `0x559477E985A1f111B21B38a726c1e3aE7A169e93`. The proxy has an empty admin slot and its implementation has no in-place upgrade entry point. The fork checks that an upgrade request from its configured admin fails and its implementation slot still selects v1 after the registered beacon switches.

1. Inventory all historical `AuthorityBound` and `AuthorityUnbound` events through a finalized block. Confirm each surviving domain's authority and the corresponding registered organization and canonical top hat. Inventory callers that store the old router address, including integrations outside the protocol registry. Freeze binding changes and membership-dependent operations for the actual cutover, then take a fresh inventory.
2. Stage and verify a new `BeaconProxy` pointing to the existing manager-owned AuthorityRouter root after that root selects v2. Initialize it in its constructor with the verified legacy Hats, OrgRegistry, PaymasterHub and admin. Preserve the same authorities, owners and valid zero/unbound states. Review the actual deployment address before submitting a governance action.
3. For every surviving binding, authorize `bindAuthority(orgId, domain, previousAuthority)` through that organization's governance and Executor. The replacement checks ownership of the canonical Hats root, the recorded org and the submitted authority. Read the new binding back. A failed or unverified binding keeps the reader migration pending.
4. After parity is established, the actual controller owner uses `adminCall` to call `OrgRegistry.setHats(newRouter)` and `PaymasterHub.setHats(newRouter)`. Verify both getters and each additional consumer, including indexers or clients with hardcoded addresses. The known-reader simulation cannot establish the complete set of independent consumers.
5. Keep the old router available during the transition. The historical snapshots contained one active Arbitrum binding and three on Gnosis. The fork replay preserved them and switched the two known protocol readers on both networks. Other Gnosis organizations retained their previous unbound state.

For a single isolated rehearsal use the production candidate plan and digest from the [staging runbook](PROTOCOL-SECURITY-UPGRADE.md).

```sh
FOUNDRY_PROFILE=production forge script \
  script/upgrades/RehearseRegistryAndModules.s.sol:RehearseRegistryAndModules \
  --sig 'run(string,bytes32)' "$PLAN" "$PLAN_SHA256" \
  --fork-url "$ARCHIVE_RPC" --fork-block-number "$BLOCK"
```

The standalone rehearsal restores the reader pointers after checking them. The combined fork calls `runWithReplacement` to retain successful reader changes while testing the remaining release steps on the same state. The production blocker stays open until the new singleton is deployed, the necessary approvals have passed, and each reader is verified at the new address.
