# Governance and cash-out gates

The combined runner checks both voting registries, the Arbitrum Hub and the Base relay at the selected block hashes. Each action occurs on a disposable fork.

## Voting organizations

The runner stages the package and exercises the real controller's upgrade calls for the Executor, MembershipAuthority, ParticipationToken and both voting roots. It checks the physical voting proxy and registry beacon and lists unfinalized action-bearing proposals on affected proxies. A read-only decoder uses the compiled storage layouts and cross-checks the live proposal count. Restricted signaling polls have no executable actions.

On the December 10 Gnosis fork, Test6 proposal 40 passed the installed v14 voting rules. Finalization replaced the active email-join allowlist root and CID in Test6’s ZkEmailInvites module. Ten other Test6 proposals, IDs 31–39 and 41, had closed with zero voters and zero raw voting power. Their actions could no longer execute. An opt-in Gnosis release also permits the exact Test6 #40 creation record to remain unexecuted if v15 rejects its execution with `ReproposalRequired`. The fleet only classifies a ballot as closed without votes after matching the physical v14 voting implementation and its linked vote-counting library. Each other unfinalized action-bearing ballot stays in the reconciliation list. [Gnosis release commands](VOTING-CUTOVER.md#finish-the-gnosis-voting-release)

Wave G retired Test, Test2, Test3, tkrjehbcuebc, Test5 and Argus on Gnosis. The fleet rehearsal checks their recorded organizations, governor and Executor identities, zero authorities, and rejection of proposal creation before and after the fork upgrade. [Wave G record](../accessv2/WAVE-G.md)

Every active Hybrid governor needs a matching authority and sufficient eligible voters and proposers under the reviewed GovernanceFactory validator. Arbitrum uses one existing eligible Poa voter. The Gnosis witness candidates in `script/config/governance-witnesses.json` came from RoleGranted and RoleClaimed logs from blocks 46,000,000 through 49,450,110 on the three native authorities. Voting power and permissions are checked against the selected fork. Override any list with comma-separated addresses in `CUTOVER_WITNESSES_<checksummed-governor-address>`. Confirm seat control with the organizations. An active Direct governor requires its own Direct ballot and subject proof. All ten organizations selected Hybrid at the historical snapshots.

## Custody

The default home rehearsal uses the active Hub and Poa governor, one eligible voter and a fork-only timelock. Poa’s Executor holds the proposal and cancellation roles. A real ballot schedules checked ownership acceptance. The script advances the timelock delay, executes and reads back both owner fields.

After migrating the route, supply `HOME_TIMELOCK`, `HOME_DELAY` (seconds) and `HOME_TIMELOCK_RUNTIME_HASH` to exercise the deployed Poa Hub controller. Its code must match the compiled Arbitrum-specific timelock. A deployment that uses an independent guardian instead must also supply `HOME_CANCELLER`. The gate clears after the Hub belongs to this controller, its pending owner is empty and governance can exercise the timelock on the fork. Signing and holder consent are separate from local impersonation.

The external gate supports a direct Arbitrum Ownable2Step contract controlled by the Poa organization. Use target-specific procedures for proxies, role administrators, other networks or other governors. Supply `HANDOFF_TARGET`, `HANDOFF_TIMELOCK`, `HANDOFF_PROPOSER`, `HANDOFF_CANCELLER`, `HANDOFF_DELAY`, `HANDOFF_TIMELOCK_RUNTIME_HASH`, `HANDOFF_TARGET_RUNTIME_HASH` and these inputs. [Handoff guide](../deploy/PROTOCOL-HANDOFF.md)

| Input | Content |
| --- | --- |
| `HANDOFF_AUTHORITY_REVIEW_FILE`, `HANDOFF_AUTHORITY_REVIEW_HASH` | Independently reviewed JSON and its approved `0x`-prefixed SHA-256. Include `target`, `timelock`, `arbitrumBlockHash`, `runtimeHash`, `custodyModel` equal to `direct-ownable2step`, lowercase `reviewedAdminSelectors` and `otherPrivilegedAccounts`. Review every delegate and alternate privilege. |
| `HANDOFF_PROBE_CALL`, `HANDOFF_PROBE_RETURN_HASH` | Exact reviewed admin call and expected Keccak-256 of the return bytes. |
| `HANDOFF_PROBE_READ`, `HANDOFF_PROBE_BEFORE_HASH`, `HANDOFF_PROBE_AFTER_HASH` | Readback calldata and distinct expected Keccak-256 return hashes before and after the call. |

The rehearsal checks the controller runtime, roles, empty ERC-1967 proxy slots, and rejection of the same mutation from an ordinary account. It submits the operation through actual governance and checks the final target state. A successful simulated handoff still requires actual authorization and finalized target custody. One tested selector cannot establish the absence of other permissions.

## Base orders and funded bridge

The transmitter rehearsal exercises the UUPS upgrade and the Circle transmitter correction on the same fork, preserving storage and the disabled funded bridge. The separate order gate tests rejection of missing evidence.

Set `CASHOUT_RECONCILIATION_FILE` and its independently approved `0x`-prefixed SHA-256 in `CASHOUT_RECONCILIATION_HASH`. Include `arbitrumBlockHash`, `baseBlockHash`, canonical `relay`, `intakeAndRetriesFrozen` and `orders`. Match the complete inventory with your source system and destination records after freezing intake and retries. An empty list remains an explicit operator attestation.

Each order needs a unique `orderId`, `sourceTx`, `terminalTx`, `terminalChain`, `outcome` and `route`. Both receipts must have succeeded in canonical blocks before or at their designated snapshots. For a settled `cctp-v1` order the checker matches the hash of the Arbitrum Circle MessageSent payload to the order ID and the Base relay CashOutDeposited event containing that same ID. Unresolved orders block release. Refunds and other providers require a protocol-specific receipt match and yield an inconclusive result.

The funded bridge also needs `CASHOUT_PROVIDER_VERIFICATION_FILE` and its approved SHA-256 in `CASHOUT_PROVIDER_VERIFICATION_HASH`. Include `baseBlockHash`, `executor`, `executorCodeHash`, `callbackRecipient`, `callbackTx`, `verifier`, `expectedAdapter`, `probeDepositor` and `signedProbeCalldata`. Use an archive RPC supporting historical call traces. The script checks the provider caller, callback selector, zero native value, token and allowance in the historical transaction. The signed probe must use the proposed adapter, a fresh request ID, a valid signature and an actually funded provider at the selected block. The fork runs the production adapter configuration, submits that delivery and verifies the allowance was consumed, the ID recorded, and the expected depositor and amount emitted in CashOutDeposited.
