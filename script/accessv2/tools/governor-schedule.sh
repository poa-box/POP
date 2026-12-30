# Source from the repository root. All reads use the chain selected by the caller.
migration_schedule_read() {
  local chain=$1 signature=$2
  shift 2
  FOUNDRY_PROFILE=production forge script script/helpers/GovernorSchedule.sol:ReadGovernorSchedule \
    --sig "$signature" "$@" --fork-url "$chain" --json
}

migration_vote_minutes() { # chain, governor, historical preference, optional explicit duration
  local chain=$1 governor=$2 preferred=$3 requested=${4:-} duration
  if [[ -n "$requested" ]]; then
    if ! [[ "$requested" =~ ^[1-9][0-9]{0,4}$ ]] || (( requested < 10 || requested > 43200 )); then
      echo "MINUTES must be between 10 and 43200 for HybridVoting" >&2
      return 1
    fi
    preferred=$requested
  fi
  duration=$(migration_schedule_read "$chain" 'voteMinutes(address,uint32)' "$governor" "$preferred" |
    jq -er '.returns.duration.value | tonumber | select(. >= 10 and . <= 43200)') || return 1
  if [[ -n "$requested" && "$duration" != "$requested" ]]; then
    echo "MINUTES=$requested is below this governor's $duration-minute minimum" >&2
    return 1
  fi
  echo "$duration"
}

wait_for_migration_execution() { # chain, governor, proposal id, optional vote-status callback and arguments
  local chain=$1 governor=$2 id=$3 bounds earliest expiry now remaining
  shift 3
  bounds=$(migration_schedule_read "$chain" 'run(address,uint256)' "$governor" "$id" |
    jq -er '[.returns.earliest.value,.returns.expiry.value] | map(tonumber) |
            select(.[0] > 0 and (.[1] == 0 or .[1] >= .[0])) | @tsv') || return 1
  read -r earliest expiry <<< "$bounds"
  echo "Proposal #$id is executable from chain timestamp $earliest (expiry $expiry, zero means unlimited)."
  while :; do
    now=$(cast block latest --rpc-url "$chain" --json | jq -er '.timestamp' | xargs cast to-dec) || return 1
    if (( expiry != 0 && now > expiry )); then
      echo "Proposal #$id expired at $expiry" >&2
      return 1
    fi
    if (( now >= earliest )); then return 0; fi
    if (( $# )); then "$@" || return 1; fi
    remaining=$(( earliest - now ))
    sleep "$(( remaining < 1800 ? remaining : 1800 ))"
  done
}
