#!/usr/bin/env bash
# migrate-kubi.sh — KUBI (Kansas Blockchain) migration with six-hour preferred vote windows (quorum 2).
#
# The second voter approves three successive rounds: all seed batches, then the cutover,
# then the board roles under the new electorate. Each uses the installed governor’s timing.
# Proposal ids and finalization receipts persist in out/kubi.state/.
#
#   caffeinate -i bash script/accessv2/tools/migrate-kubi.sh 2>&1 | tee kubi-migration.log
set -euo pipefail

verify_execution() { # transaction hash, proposal id, reviewed JSON batch
  local executor
  executor=$(cast call "$HV" 'executor()(address)' --rpc-url "$CHAIN")
  cast receipt "$1" --rpc-url "$CHAIN" --json | python3 script/accessv2/tools/verify-execution.py \
    "$HV" "$executor" "$2" "$(cast keccak 'Winner(uint256,uint256,bool,bool,uint64)')" "$(cast keccak 'BatchExecuted(uint256,uint256)')" "$3"
}

cd "$(dirname "$0")/../../.."   # repo root, wherever invoked from
. script/accessv2/tools/governor-schedule.sh

if [ -f .env ]; then set -a; . ./.env; set +a; fi
KEY="${PRIVATE_KEY:-${DEPLOYER_PRIVATE_KEY:-}}"
[ -n "$KEY" ] || { echo "STOP: no PRIVATE_KEY / DEPLOYER_PRIVATE_KEY in .env"; exit 1; }
SENDER=0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9

CHAIN=gnosis
FORK=gnosis-gateway
FORK2=gnosis-drpc   # fallback: gateway.fm storage fetches flake under fork load (seen 2026-09-02)
HV=0x13CBd5eD47bF177968B24D84516a75879c23971E
HV_LC=$(echo "$HV" | tr 'A-F' 'a-f')
GAS=5000000
KUBI_MINUTES=${KUBI_MINUTES:-${MINUTES:-}}
STATE=script/accessv2/out/kubi.state
SUBGRAPH='https://api.studio.thegraph.com/query/73367/poa-gnosis-v-1/version/latest'
mkdir -p "$STATE"

migrated() { # true if KUBI's authority is already unpaused (cutover done)
  local DDp=0x4aC8B5ebEb9D8C3dE3180ddF381D552d59e8835a SALT ADDR P
  SALT=$(cast call --rpc-url $CHAIN $DDp "computeSalt(string,string)(bytes32)" "MembershipAuthorityProxy:KUBI" "v1" 2>/dev/null) || return 1
  ADDR=$(cast call --rpc-url $CHAIN $DDp "computeAddress(bytes32)(address)" $SALT 2>/dev/null) || return 1
  P=$(cast call --rpc-url $CHAIN $ADDR "paused()(bool)" 2>/dev/null) || return 1
  [ "$P" = "false" ]
}

vote_count() { # $1 proposal id -> prints the subgraph's vote count (may lag ~a minute)
  curl -s -X POST "$SUBGRAPH" -H 'Content-Type: application/json' \
    -d "{\"query\":\"{ proposal(id: \\\"${HV_LC}-$1\\\") { votes { id } } }\"}" 2>/dev/null \
    | python3 -c "import json,sys
try: print(len(json.load(sys.stdin)['data']['proposal']['votes']))
except Exception: print('?')" 2>/dev/null || echo "?"
}

create_and_vote() { # $1 kind  $2 index — creates (or resumes) + votes; sets CV_ID
  local IDFILE="$STATE/$1.$2.id" OUT ID
  local JSON="script/accessv2/out/kubi.$1.$2.json"
  local DIGEST
  DIGEST=$(shasum -a 256 "$JSON" | awk '{print $1}')
  if [ -f "$IDFILE" ]; then
    CV_ID=$(cat "$IDFILE")
    if [ ! -f "$IDFILE.verified" ] || [ "$(cat "$IDFILE.verified")" != "$CV_ID $DIGEST" ]; then
      [ -f "$IDFILE.creation-tx" ] || { echo "Record the original signed creation hash in $IDFILE.creation-tx to verify this older saved ballot"; exit 1; }
      local creation_tx history parent duration
      creation_tx=$(cat "$IDFILE.creation-tx")
      history=$(python3 script/accessv2/tools/verify-execution.py --saved-creation-schedule "$CHAIN" "$HV" "$SENDER" "$creation_tx")
      read -r parent duration <<< "$history"
      OUT=$(ORG=KUBI KIND=$1 INDEX=$2 MINUTES=$duration FOUNDRY_PROFILE=production forge script \
        script/accessv2/MigrateOrgToAuthority.s.sol:CreateMigrationProposal --rpc-url "$CHAIN" --fork-block-number "$parent" --sender "$SENDER" 2>&1)
      ID=$(echo "$OUT" | python3 script/accessv2/tools/verify-execution.py --existing-tx "$CHAIN" "$HV" "$SENDER" "$creation_tx")
      [ "$ID" = "$CV_ID" ] || { echo "Saved id does not match the signed creation receipt"; exit 1; }
      echo "$ID $DIGEST" > "$IDFILE.verified"
    fi
    echo "$JSON" > "$STATE/batch.$CV_ID"
    # Re-attempt the self-vote (no-op revert if already voted) — covers a crash between create and vote.
    ORG=KUBI ID=$CV_ID FOUNDRY_PROFILE=production forge script \
      script/accessv2/MigrateOrgToAuthority.s.sol:VoteMigrationProposal \
      --rpc-url $CHAIN --broadcast --slow --sender $SENDER >/dev/null 2>&1 || true
    echo "── [KUBI] $1.$2: resuming as proposal #$CV_ID (created; self-vote ensured)"
    return 0
  fi
  [ -f "$JSON" ] || { echo "STOP: $JSON missing"; exit 1; }
  local BEFORE minutes
  minutes=$(migration_vote_minutes "$CHAIN" "$HV" 360 "${KUBI_MINUTES:-}")
  BEFORE=$(cast block-number --rpc-url "$CHAIN")
  OUT=$(ORG=KUBI KIND=$1 INDEX=$2 MINUTES=$minutes FOUNDRY_PROFILE=production forge script \
        script/accessv2/MigrateOrgToAuthority.s.sol:CreateMigrationProposal \
        --rpc-url $CHAIN --broadcast --slow --sender $SENDER 2>&1) || true
  ID=$(echo "$OUT" | python3 script/accessv2/tools/verify-execution.py --created-id "$CHAIN" "$HV" "$SENDER" "$BEFORE")
  [ -n "$ID" ] || { echo "$OUT" | tail -12; echo "STOP: create failed for $1.$2"; exit 1; }
  echo "$ID $DIGEST" > "$IDFILE.verified"
  echo "$ID" > "$IDFILE"
  echo "$JSON" > "$STATE/batch.$ID"
  ORG=KUBI ID=$ID FOUNDRY_PROFILE=production forge script \
    script/accessv2/MigrateOrgToAuthority.s.sol:VoteMigrationProposal \
    --rpc-url $CHAIN --broadcast --slow --sender $SENDER >/dev/null 2>&1 \
    || { echo "STOP: your vote on #$ID failed"; exit 1; }
  echo "── [KUBI] $1.$2: created proposal #$ID, your vote cast (1/2)"
  CV_ID=$ID
}

report_vote_count() {
  local id=$1 count end remaining
  count=$(vote_count "$id")
  echo "   [$(date '+%H:%M')] proposal #$id recorded votes (subgraph): $count/2"
  end=$(cast call "$HV" 'proposalEndTimestamp(uint256)(uint64)' "$id" --rpc-url "$CHAIN" | awk '{print $1}')
  remaining=$(( end - $(date +%s) ))
  if [[ "$count" =~ ^[0-9]+$ ]] && (( count < 2 && remaining > 0 && remaining < 7200 )); then
    echo "   Second vote needed on #$id within $remaining seconds."
  fi
}

announce_and_verify() { # $1 proposal id — announce; PASS iff Winner(valid=true, executed=true)
  local id=$1 TX
  if [ -f "$STATE/receipt.$id" ] && verify_execution "$(cat "$STATE/receipt.$id")" "$id" "$(cat "$STATE/batch.$id")"; then
    return 0
  fi
  wait_for_migration_execution "$CHAIN" "$HV" "$id" report_vote_count "$id"
  if ! cast call "$HV" 'announceWinner(uint256)' "$id" --from "$SENDER" --rpc-url "$CHAIN"; then
    echo "STOP: proposal #$id could not be finalized on-chain. If it has executed, record its verified transaction in $STATE/receipt.$id."
    return 1
  fi
  TX=$(cast send $HV 'announceWinner(uint256)' "$id" --gas-limit $GAS --rpc-url $CHAIN \
       --private-key "$KEY" --json | python3 -c "import json,sys; print(json.load(sys.stdin)['transactionHash'])")
  echo "   #$id announced: $TX"
  echo "$TX" > "$STATE/receipt.$id"
  verify_execution "$TX" "$id" "$(cat "$STATE/batch.$id")"
}

forge_fork() { # $1 contract-target  $2.. extra env assignments handled by caller — retries on the fallback RPC
  local TARGET=$1 F
  for F in $FORK $FORK2; do
    if ORG=KUBI FOUNDRY_PROFILE=production forge script "script/accessv2/$TARGET" --fork-url $F >/dev/null 2>&1; then
      return 0
    fi
    echo "   ($TARGET on $F failed — trying fallback RPC)"
  done
  return 1
}

regen() {
  bash script/accessv2/tools/enumerate-wearers.sh >/dev/null 2>&1
  bash script/accessv2/tools/enumerate-tm-perms.sh >/dev/null 2>&1
  bash script/accessv2/tools/enumerate-subject-metadata.sh >/dev/null 2>&1
  forge_fork "MigrateOrgToAuthority.s.sol:GenerateBatches" || { echo "STOP: GenerateBatches failed"; exit 1; }
  echo "── [KUBI] batches regenerated"
}

# ════════════════════════════════════════════════════════════════════════════
board_roles() {
  if [ -f "$STATE/roles.done" ]; then return 0; fi
  # Legacy runs may have created a roles proposal against the former electorate.
  # A distinct state key creates a fresh ballot under the active authority.
  if [ ! -f "$STATE/roles.1.id" ] || [ ! -f "$STATE/roles.post-cutover" ]; then
    if [ -f "$STATE/roles.1.id" ]; then mv "$STATE/roles.1.id" "$STATE/roles.1.pre-cutover.id"; fi
    ORG=KUBI FOUNDRY_PROFILE=production forge script script/accessv2/KubiRoles.s.sol:GenerateKubiRoles \
      --fork-url $CHAIN >/dev/null 2>&1 || { echo "STOP: GenerateKubiRoles failed"; exit 1; }
    touch "$STATE/roles.post-cutover"
  fi
  create_and_vote roles 1
  echo "ROUND 3: second voter, approve the board roles on proposal #$CV_ID before its deadline."
  announce_and_verify "$CV_ID"
  touch "$STATE/roles.done"
}

if migrated; then
  board_roles
  echo "KUBI migration and board roles complete."
  exit 0
fi
echo "════════════ MIGRATING KUBI (requested vote duration: ${KUBI_MINUTES:-360}m, quorum 2) ════════════"

# Phase 1: rehearsal + predeploy + regen — skipped entirely once seeds exist (resume).
if [ ! -f "$STATE/seed.1.id" ]; then
  bash script/accessv2/tools/enumerate-wearers.sh >/dev/null 2>&1
  bash script/accessv2/tools/enumerate-tm-perms.sh >/dev/null 2>&1
  bash script/accessv2/tools/enumerate-subject-metadata.sh >/dev/null 2>&1
  echo "── [KUBI] final rehearsal incl. board-roles batch (a few minutes)..."
  REH_OK=""
  for F in $FORK $FORK2; do
    if FOUNDRY_PROFILE=production forge script script/accessv2/KubiRoles.s.sol:SimKubiRoles \
       --fork-url $F 2>&1 | grep -q "KUBI board roles sim complete"; then REH_OK=1; break; fi
    echo "   (rehearsal on $F did not complete — trying fallback RPC)"
  done
  [ -n "$REH_OK" ] || { echo "STOP: rehearsal did not PASS on either RPC — do not proceed; send this to Claude"; exit 1; }
  echo "   rehearsal PASS ✓"
  ORG=KUBI FOUNDRY_PROFILE=production forge script script/accessv2/MigrateOrgToAuthority.s.sol:PredeployAuthority \
    --rpc-url $CHAIN --broadcast --slow --sender $SENDER >/dev/null 2>&1 || { echo "STOP: predeploy failed"; exit 1; }
  echo "── [KUBI] authority predeployed ✓"
  regen
fi

# Phase 2: create + self-vote ALL seed proposals up front (announce order enforces chunk order).
N=$(ls script/accessv2/out/kubi.seed.*.json 2>/dev/null | wc -l | tr -d ' ')
[ "$N" -ge 1 ] || { echo "STOP: no kubi.seed.*.json files"; exit 1; }
SEED_IDS=()
for i in $(seq 1 $N); do create_and_vote seed $i; SEED_IDS+=("$CV_ID"); done

if [ ! -f "$STATE/seeds.done" ]; then
  echo ""
  echo "   🔔🔔 ROUND 1 — SECOND VOTER: approve (option index 0) on ALL of these KUBI proposals 🔔🔔"
  for id in "${SEED_IDS[@]}"; do
    echo "   proposal #$id voting closes at $(cast call "$HV" 'proposalEndTimestamp(uint256)(uint64)' "$id" --rpc-url "$CHAIN")"
  done
  echo ""
  # Wait for each seed's own execution window in dependency order.
  for id in "${SEED_IDS[@]}"; do announce_and_verify "$id"; done
  touch "$STATE/seeds.done"
  echo "── [KUBI] all $N seed proposals executed ✓"
fi

# Optional gate: STOP_AFTER_ROUND1=1 ends the run here so YOU choose when round 2 (and its
# join-freeze) begins. Re-running resumes exactly at round 2 — nothing round-1 is redone.
if [ -n "${STOP_AFTER_ROUND1:-}" ] && [ ! -f "$STATE/cutover.1.id" ]; then
  echo ""
  echo "⏸  Round 1 complete (all seeds executed). Round 2 NOT started (STOP_AFTER_ROUND1 set)."
  echo "   When your second voter is ready for the cutover vote, re-run:"
  echo "   caffeinate -i bash script/accessv2/tools/migrate-kubi.sh 2>&1 | tee -a kubi-migration.log"
  exit 0
fi

# Counts in the cutover verifier depend on the completed seeds.
if [ ! -f "$STATE/cutover.1.id" ]; then regen; fi
create_and_vote cutover 1
CUT_ID=$CV_ID
echo "ROUND 2: second voter, approve the cutover on proposal #$CUT_ID before its deadline."
announce_and_verify "$CUT_ID"
migrated || { echo "STOP: receipt verified but the authority is still paused"; exit 1; }
touch "$STATE/cutover.done"
board_roles
echo "KUBI migration and board roles complete."
