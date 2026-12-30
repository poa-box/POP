"""Create, vote on, or finalize one reviewed Decentral Park recovery ballot on Gnosis."""
import argparse
from datetime import datetime, timezone
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.error import URLError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[2]
GOV = "0x1b80ca1ef7f274e141658a666fc12277957bf7a1"
EXECUTOR = "0x2a01133997abe2a001862cf0b03b22fe958fa4bc"
PROPOSER = "0xA6F4D9f44Dd980b7168D829d5f74c2b00a46b2c9"
CHECKPOINT = 49722550  # DCP already had proposals 0–13, none of them a recovery ballot.
BASE_COUNT = 14
RPC = os.getenv("GNOSIS_RPC_URL", "https://rpc.gnosischain.com")
STAGES = ("remove", "proposers", "quorum", "restore")
PROPOSERS_CREATION_HASH = "0x115715f64c0dcb2e1df4d0fea7d16167444f30e5e19a7cbd4795e90bef163d0d"
LEGACY_CREATION_HASHES = {
    "remove": "0xd337a371af71427811f8ac9de29514b924cb81474fb1a734a00d5a740294c72e",
    "quorum": "0x8d397e032dd74a6b47b357965d65fc6283dd0b429473b610ace3eb298c0ad4d7",
    "restore": "0xdbe2c4addc11447f34ee1e0c145483983fbde87e51c7ac85fef20ddc14843693",
}


class RecoveryError(Exception):
    pass


def rpc(method, params):
    req = Request(RPC, data=json.dumps({"id": 1, "jsonrpc": "2.0", "method": method, "params": params}).encode(),
                  headers={"Content-Type": "application/json", "User-Agent": "dcp-recovery/1"})
    with urlopen(req, timeout=30) as response:
        data = json.load(response)
    if "error" in data:
        raise RecoveryError(f"{method} failed: {data['error'].get('message', 'RPC error')}")
    if data.get("result") is None:
        raise RecoveryError(f"{method} returned no result. Recheck this RPC.")
    return data["result"]


@lru_cache(maxsize=None)
def cast(*args):
    return subprocess.check_output(
        ["cast", *args], text=True, env={**os.environ, "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1"}
    ).strip()


def topic(signature):
    return cast("keccak", signature)


def word(value):
    return f"0x{value:064x}"


def read_int(signature, block, *args):
    call = {"to": GOV, "data": cast("calldata", signature, *map(str, args))}
    return int(rpc("eth_call", [call, hex(block)]), 16)


def logs(first, last, topics):
    # Bound each governor event query to the public Gnosis endpoint's block range.
    found = []
    for low in range(first, last + 1, 5000):
        query = {"fromBlock": hex(low), "toBlock": hex(min(low + 4999, last)), "address": GOV, "topics": topics}
        found.extend(rpc("eth_getLogs", [query]))
    return sorted((e for e in found if not e.get("removed")), key=lambda e: (int(e["blockNumber"], 16), int(e["logIndex"], 16)))


def reviewed_creation_inputs(stage, plan):
    raw = plan["transaction"]["data"].lower()
    # createProposal(bytes,bytes32,uint32,...): duration is the third ABI head word after its selector.
    start = 10 + 2 * 64
    if raw[start:start + 64] != word(10)[2:] or plan["votingPeriodMinutes"] != 10:
        raise RecoveryError("The current recovery proposal must use the reviewed 10-minute voting period.")
    if stage == "proposers":
        if cast("keccak", raw) != PROPOSERS_CREATION_HASH:
            raise RecoveryError("The proposer-permission ballot differs from the reviewed 10-minute proposal.")
        return {raw}
    legacy = raw[:start] + word(72 * 60)[2:] + raw[start + 64:]
    if cast("keccak", legacy) != LEGACY_CREATION_HASHES[stage]:
        raise RecoveryError("The ballot no longer matches the previously reviewed actions and description.")
    return {raw, legacy}


def discover(stage, plan, head):
    height = int(head["number"], 16)
    if height < CHECKPOINT:
        raise RecoveryError("Gnosis RPC is behind the reviewed checkpoint.")
    count = read_int("proposalsCount()", height)
    if count < BASE_COUNT:
        raise RecoveryError("Proposal count is below the reviewed checkpoint.")
    if count == BASE_COUNT:
        return None
    expected = reviewed_creation_inputs(stage, plan)
    proposals = {}
    unrestricted = topic("NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)")
    restricted = topic("NewHatProposal(uint256,bytes,bytes32,uint8,uint64,uint64,uint256[])")
    seen = set()
    for event in logs(CHECKPOINT + 1, height, [[unrestricted, restricted]]):
        pid = int(event["data"][2:66], 16)
        seen.add(pid)
        if event["topics"][0] != unrestricted:
            continue
        tx = rpc("eth_getTransactionByHash", [event["transactionHash"]])
        if ((tx["to"] or "").lower() == GOV and tx["from"].lower() == PROPOSER.lower()
                and tx["input"].lower() in expected and tx["blockHash"] == event["blockHash"]):
            proposals[pid] = (pid, int(event["blockNumber"], 16), tx["hash"])
    if len(seen) != count - BASE_COUNT or min(seen, default=0) != BASE_COUNT or max(seen, default=0) != count - 1:
        raise RecoveryError("RPC proposal logs differ from the on-chain count. Check status with another Gnosis RPC.")
    if len(proposals) > 1:
        raise RecoveryError("Multiple operator proposals match this exact ballot. Review their IDs before proceeding.")
    return next(iter(proposals.values()), None)


def affirmative_receipt(receipt, pid, count):
    expected_id = word(pid)
    for name, emitter in [("BatchExecuted(uint256,uint256)", EXECUTOR),
                          ("ProposalExecuted(uint256,uint256,uint256)", GOV),
                          ("Winner(uint256,uint256,bool,bool,uint64)", GOV)]:
        entries = [item for item in receipt["logs"] if item["address"].lower() == emitter
                   and item["topics"][:2] == [topic(name), expected_id]]
        if len(entries) != 1:
            return False
        entry = entries[0]
        if name.startswith("Batch"):
            ok = len(entry["topics"]) == 2 and int(entry["data"], 16) == count
        elif name.startswith("Proposal"):
            ok = entry["topics"][2:] == [word(0)] and int(entry["data"], 16) == count
        else:
            ok = entry["topics"][2:] == [word(0)] and entry["data"][2:130] == word(1)[2:] * 2
        if not ok:
            return False
    return int(receipt["status"], 16) == 1


def outcome(proposal, head, count):
    pid, start, _ = proposal
    winners = logs(start, int(head["number"], 16), [topic("Winner(uint256,uint256,bool,bool,uint64)"), word(pid)])
    if not winners:
        return None, None
    last_winner = winners[-1]
    tx_hash = last_winner["transactionHash"]
    receipt = rpc("eth_getTransactionReceipt", [tx_hash])
    if receipt["blockHash"] != last_winner["blockHash"] or int(receipt["status"], 16) != 1:
        raise RecoveryError("Winner log and receipt disagree. Recheck the canonical block.")
    if affirmative_receipt(receipt, pid, count):
        return "executed", tx_hash
    retryable = any(e["address"].lower() == GOV and e["topics"][:2] ==
                    [topic("ProposalExecutionFailed(uint256,uint256,bytes)"), word(pid)] for e in receipt["logs"])
    if retryable:
        return "execution failed", tx_hash
    if last_winner["topics"][2:] == [word(0)] and int(last_winner["data"][2:66], 16) == 1:
        return "affirmative execution unverified", tx_hash
    return "closed without approval", tx_hash


def votes(proposal, head):
    pid, start, _ = proposal
    entries = logs(start, int(head["number"], 16), [topic("VoteCast(uint256,address,uint8[],uint8[],uint256[],uint64)"), word(pid)])
    voters = {}
    for event in entries:
        indexes, weights, _, _ = json.loads(cast("abi-decode", "vote()(uint8[],uint8[],uint256[],uint64)", event["data"], "--json"))
        approval = sum(weight for index, weight in zip(indexes, weights) if index == 0)
        voters["0x" + event["topics"][2][-40:].lower()] = (approval, event["transactionHash"])
    return voters


def require_execution(stage, plans, head):
    plan = plans[stage]
    earlier = discover(stage, plan, head)
    if not earlier or outcome(earlier, head, len(plan["options"][0]["calls"]))[0] != "executed":
        raise RecoveryError(f"The {stage} proposal must have a verified successful execution first.")


def forge(script, sig, parameters, signer, *, broadcast=True):
    path = f"script/upgrades/{script}.s.sol:{script}"
    cmd = ["forge", "script", path, "--sig", sig, *parameters, "--rpc-url", RPC,
           "--sender", signer]
    if broadcast:
        confirmed = int(rpc("eth_getTransactionCount", [signer, "latest"]), 16)
        pending = int(rpc("eth_getTransactionCount", [signer, "pending"]), 16)
        if pending > confirmed:
            raise RecoveryError(f"{signer} has an unconfirmed transaction. Wait for its receipt before signing again.")
        cmd.extend(["--broadcast", "--slow", "--gas-estimate-multiplier", "200"])
    result = subprocess.run(cmd, cwd=ROOT, env={**os.environ, "FOUNDRY_PROFILE": "production"})
    if result.returncode:
        if broadcast:
            raise RecoveryError("Forge did not complete. If it submitted a transaction, confirm its receipt or replacement before retrying.")
        raise RecoveryError("The current on-chain state could not be confirmed. Review the simulation output above.")


def verify_result(stage):
    forge("DCPRecoveryBallot", "verifyResult(string)", [stage], PROPOSER, broadcast=False)
    print(f"Current {stage} postconditions verified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=STAGES)
    parser.add_argument("action", choices=["status", "create", "vote", "finalize"])
    args = parser.parse_args()
    if int(rpc("eth_chainId", []), 16) != 100:
        raise RecoveryError("This operation requires Gnosis chain 100.")
    signer = os.getenv("DCP_SIGNER", PROPOSER)
    if not re.fullmatch(r"0x[0-9a-fA-F]{40}", signer):
        raise RecoveryError("DCP_SIGNER must be a public address.")
    plans = json.loads((ROOT / "script/config/decentral-park-recovery.json").read_text())
    plan = plans[args.stage]
    count = len(plan["options"][0]["calls"])
    head = rpc("eth_getBlockByNumber", ["latest", False])
    proposal = discover(args.stage, plan, head)
    if not proposal:
        if args.action == "status":
            print(f"No operator-signed {args.stage} proposal has been mined.")
            return
        if args.action != "create":
            raise RecoveryError("Create the reviewed proposal first.")
        if signer.lower() != PROPOSER.lower():
            raise RecoveryError("Creation requires the reviewed DCP proposer address.")
        if args.stage == "restore":
            require_execution("remove", plans, head)
            require_execution("proposers", plans, head)
            require_execution("quorum", plans, head)
        reviewed_next_id = read_int("proposalsCount()", int(head["number"], 16))
        forge("DecentralParkRecovery", "createReviewed(string,uint256)", [args.stage, str(reviewed_next_id)], signer)
        head = rpc("eth_getBlockByNumber", ["latest", False])
        proposal = discover(args.stage, plan, head)
        if not proposal:
            raise RecoveryError("No matching mined creation transaction yet. Confirm the original receipt or replacement before retrying.")
    pid, creation_block, creation = proposal
    deadline = read_int("proposalEndTimestamp(uint256)", int(head["number"], 16), pid)
    now = int(head["timestamp"], 16)
    print(f"Proposal #{pid} created in {creation}. Voting closes {datetime.fromtimestamp(deadline, timezone.utc).isoformat()}.", flush=True)
    result, tx_hash = outcome(proposal, head, count)
    if result:
        print(f"{result}: {tx_hash}")
        if result == "executed":
            verify_result(args.stage)
            return
        if args.action == "status":
            return
        if result != "execution failed" or args.action != "finalize":
            raise RecoveryError("No action submitted. Review the recorded outcome.")
    if args.action == "create":
        return
    existing = votes(proposal, head)
    if args.action == "status":
        approvals = sum(1 for weight, _ in existing.values() if weight == 100)
        quorum = read_int("quorum()", int(head["number"], 16))
        print(f"{approvals} full approval vote(s) from {len(existing)} total voter(s). Current global quorum {quorum}.")
        print("Voting is open." if now <= deadline else "Voting has closed.")
        return
    if args.action == "vote":
        if signer.lower() in existing:
            approval, tx_hash = existing[signer.lower()]
            if approval != 100:
                raise RecoveryError(f"This address already allocated {approval}% to approval in {tx_hash}. It cannot vote again.")
            print(f"This address already voted 100% for approval in {tx_hash}.")
            return
        if now > deadline:
            raise RecoveryError("Voting has closed.")
    elif now <= deadline:
        raise RecoveryError("Voting is still open. Run finalize after the displayed deadline.")
    function = "approve" if args.action == "vote" else "finalize"
    forge("DCPRecoveryBallot", function + "(string,uint256,address,uint256)",
          [args.stage, str(pid), signer, str(creation_block)], signer)
    head = rpc("eth_getBlockByNumber", ["latest", False])
    if args.action == "vote":
        recorded = votes(proposal, head).get(signer.lower())
        if not recorded or recorded[0] != 100:
            raise RecoveryError("No confirmed 100% approval from this signer. Check status before retrying.")
        print(f"Approval vote confirmed: {recorded[1]}")
    else:
        result, tx_hash = outcome(proposal, head, count)
        if result != "executed":
            raise RecoveryError(f"Affirmative execution unverified: {result or 'pending'}, {tx_hash or 'check status'}.")
        print(f"Verified approved execution of {count} action(s): {tx_hash}")
        verify_result(args.stage)


if __name__ == "__main__":
    try:
        main()
    except (RecoveryError, URLError, subprocess.CalledProcessError, ValueError, OSError) as error:
        sys.exit(str(error))
