#!/usr/bin/env bash
# ============================================================================
# run-proposal.sh — ONE command per migration proposal: create → vote → wait →
# announceWinner → verify the batch actually executed.
#
#   Usage:  bash script/accessv2/tools/run-proposal.sh <ORG> <KIND> <INDEX> [MINUTES]
#   e.g.:   bash script/accessv2/tools/run-proposal.sh TEST6 seed 2
#           bash script/accessv2/tools/run-proposal.sh TEST6 cutover 1
#
# Requires: source .env first (DEPLOYER_PRIVATE_KEY); run from the repo root.
# For KUBI (voting quorum 2): this script casts YOUR vote, then waits the window —
# have the second voter vote (frontend) DURING that window before it announces.
# ============================================================================
set -euo pipefail
. script/accessv2/tools/governor-schedule.sh

verify_execution() { # transaction hash, proposal id, reviewed JSON batch
  local executor
  executor=$(cast call "$HV" 'executor()(address)' --rpc-url "$CHAIN")
  cast receipt "$1" --rpc-url "$CHAIN" --json | python3 script/accessv2/tools/verify-execution.py \
    "$HV" "$executor" "$2" "$(cast keccak 'Winner(uint256,uint256,bool,bool,uint64)')" "$(cast keccak 'BatchExecuted(uint256,uint256)')" "$3"
}


# Self-contained: load .env from the repo root ourselves (forge does this too; plain shells do not).
if [ -f .env ]; then set -a; . ./.env; set +a; fi
# Key resolution matches the forge scripts: PRIVATE_KEY first, then DEPLOYER_PRIVATE_KEY.
KEY="${PRIVATE_KEY:-${DEPLOYER_PRIVATE_KEY:-}}"
[ -n "$KEY" ] || { echo "❌ no PRIVATE_KEY / DEPLOYER_PRIVATE_KEY in .env or the environment"; exit 1; }

ORG="${1:?ORG required: TEST6|DP|KUBI|POA}"
KIND="${2:?KIND required: seed|cutover}"
INDEX="${3:?INDEX required}"

SENDER=0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9

case "$ORG" in
  TEST6) CHAIN=gnosis;   HV=0xF642DdE77848dC195c8089F4042A311Ed650d7a6; GAS=4000000; ORGFILE=test6 ;;
  DP)    CHAIN=gnosis;   HV=0x1B80CA1EF7F274E141658A666fc12277957bF7A1; GAS=4000000; ORGFILE=decentralpark ;;
  KUBI)  CHAIN=gnosis;   HV=0x13CBd5eD47bF177968B24D84516a75879c23971E; GAS=5000000; ORGFILE=kubi ;;
  POA)   CHAIN=arbitrum; HV=0x34aa1bD79a3A5eb5d2B208eb4f091ccF6B1081d5; GAS=4000000; ORGFILE=poa ;;
  *) echo "unknown ORG $ORG"; exit 1 ;;
esac
MINUTES=$(migration_vote_minutes "$CHAIN" "$HV" 15 "${4:-${MINUTES:-}}")

JSON="script/accessv2/out/${ORGFILE}.${KIND}.${INDEX}.json"
[ -f "$JSON" ] || { echo "❌ $JSON not found — run GenerateBatches first"; exit 1; }

echo "══ [$ORG] $KIND.$INDEX on $CHAIN (window ${MINUTES}m, announce gas $GAS)"

# 1. CREATE — capture the proposal id from the helper's output.
BEFORE=$(cast block-number --rpc-url "$CHAIN")
CREATE_OUT=$(ORG=$ORG KIND=$KIND INDEX=$INDEX MINUTES=$MINUTES FOUNDRY_PROFILE=production \
  forge script script/accessv2/MigrateOrgToAuthority.s.sol:CreateMigrationProposal \
  --rpc-url $CHAIN --broadcast --slow --sender $SENDER 2>&1)
ID=$(echo "$CREATE_OUT" | python3 script/accessv2/tools/verify-execution.py --created-id "$CHAIN" "$HV" "$SENDER" "$BEFORE")
echo "   proposal id: $ID"

# 2. VOTE (option 0, weight 100) from the operator key.
ORG=$ORG ID=$ID FOUNDRY_PROFILE=production \
  forge script script/accessv2/MigrateOrgToAuthority.s.sol:VoteMigrationProposal \
  --rpc-url $CHAIN --broadcast --slow --sender $SENDER > /dev/null 2>&1 \
  && echo "   voted ✓" || { echo "❌ vote failed"; exit 1; }

echo "Have eligible voters meet the organization's configured quorum and support threshold on #$ID in the next ${MINUTES} minutes."

# 3. Wait for this proposal's execution window on-chain.
wait_for_migration_execution "$CHAIN" "$HV" "$ID"

# 4. ANNOUNCE with the explicit gas limit (try/catch defeats estimation).
TX=$(cast send $HV 'announceWinner(uint256)' $ID --gas-limit $GAS --rpc-url $CHAIN \
  --private-key "$KEY" --json | python3 -c "import json,sys; print(json.load(sys.stdin)['transactionHash'])")
echo "   announced: $TX"

verify_execution "$TX" "$ID" "$JSON"
echo "Executor receipt verified for proposal #$ID"
