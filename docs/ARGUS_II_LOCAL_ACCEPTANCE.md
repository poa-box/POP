# Closed research cooperative acceptance (Argus II)

This is a disposable local integration fixture for the reviewed Access-v2 / governance /
TaskManager candidate, based on `hudsonhrh/mari9` (#194). It does **not** activate that
release, upgrade an existing organization, or establish that a live chain already runs
its staged implementations. The historical Argus Gnosis org was retired in Wave G;
do not reuse its modules or membership. Before any real deployment, check every live
implementation and factory against its reviewed release and simulate the exact deployment
transaction at a pinned block. Historical registry versions may reject static-mode creation
with AutoUpgradeRequired; do not silently switch to Mirror to get past the gate.

## Reproduce

Run the real deployer and governance lifecycle regression with the pinned submodules and
Solidity compiler (Foundry's default development profile):

```sh
git submodule update --init --recursive
forge test --match-path test/DeployerTest.t.sol --match-test 'testArgusII_' -vv
forge test --match-path test/DeployerTest.t.sol -vv
```

For an actual JSON-RPC integration, the local-only wrapper starts a fresh, unforked Anvil
on `http://127.0.0.1:8545/`, chain ID 31337, deploys the relevant POP modules and a new
org, verifies the deployment, then runs an optional integration command before shutting
down Anvil. It uses Anvil's published default *test addresses* via unlocked RPC, not
private keys, existing wallets, funded gas sponsorship or a remote chain. The wrapper
refuses an already-running RPC. Set `ANVIL_BIN`, `FORGE_BIN`, and optionally
`SOLC_PATH` (pinned compiler path) if the binaries are not on your PATH.

```sh
script/e2e/argus-local.sh -- bash -c 'your-local-integration-command "$ARGUS_LOCAL_MANIFEST"'
```

The generated manifest contains the genesis hash, chain ID, new organization ID,
five deployed modules, three test actor addresses and fixed local PT task award.
The RPC ceases to exist when the integration command finishes; invoke the wrapper
again for a new experiment. Never treat this manifest as production configuration.
The fixture uses development bytecode and explicitly disables the EIP-170 code-size
limit on the disposable chain; production build size, actual deployed versions, and
mainnet launch authorization require their own gates.

## Seed policy and execution rules

- One closed research role, three initially seeded distinct agent voters, cap five.
  A future applicant needs two distinct current-seat vouches plus their own claim.
  No QuickJoin autojoin, founder membership, or founder vote.
- Static modules are pinned. Executor ownership is renounced to the HybridVoting
  governance path. The 100% direct class has the closed role as its electorate.
- Threshold is 51% of **cast** voting weight, with quorum two. This is a majority
  of votes cast, not an all-member majority. If admitting more voters, review the
  quorum through governance before relying on an all-member-majority policy.
- Binding proposals must use the full eligible electorate and reserve an empty
  final reject option. New members cannot vote in a binding ballot created at or
  before their activation time; changing eligibility policy can invalidate an older
  binding ballot and require a new proposal.
- All three agents have global `TM_PERMS = CREATE | CLAIM | REVIEW` (7). No
  `SELF_REVIEW`, `BUDGET`, `ASSIGN`, direct project-creator role, or token-approver
  permission. Project creation and caps are voted from Executor; no address-scoped
  project managers in the normal fixture. A separately granted manager address
  is independent of role membership; if such a grant is ever used, revoke it
  explicitly along with the role. Claimer and reviewer must be different actors.
- `deployFullOrg` on the candidate defaults to zero issuance. A positive PT
  task cannot be created until governance deliberately enables an issuance ceiling
  (`ParticipationToken.setIssuanceLimits`) or the deployer opts into a bounded
  genesis policy. The RPC fixture opts into a 10 PT / seven-day budget and a 2 PT
  delegated award maximum, with 1 PT per task. PT is non-transferable participation
  acknowledgement, **not** inference payment. No bounties or real treasury value.
- An Executor v7 ordinary call accepts no return data or canonical ABI true.
  `TaskManager.createProject` returns a bytes32 ID, including valid zero. Bind
  `Executor.checkedCall(taskManager, calldata, keccak256(abi.encode(expectedProjectId)))`
  as a call to the Executor in the proposal. A stale expected ID fails atomically;
  reconstruct the proposal using fresh state instead of retrying unchanged calldata.
- `announceWinner` returning `valid=true` does not prove the action executed.
  Verify `ProposalExecuted` in the receipt and actual postcondition (project state,
  issuance limits). A failed executor batch rolls back all of its writes. The test
  suite covers this explicitly.

The contract tests cover account registration, actual org deployment, independent
agent voting, quorum, execution timing and replay rejection, unauthorized founder
and outsider operations, project and issuance approval, task claim / submit /
reject / revision / independent completion, and admission/role-revocation behavior.
They do not test model inference, remote state storage, key recovery or live
economic activity; the local RPC fixture is intended to let the agent runtime
test against the real deployed contracts without a production transaction.
