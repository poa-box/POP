"""Verify one affirmative ballot's finalization against its reviewed batch."""
import json
import re
import subprocess
import sys


def matches(receipt, address, topic, proposal_id):
    return [
        entry for entry in receipt["logs"]
        if entry["address"].lower() == address.lower()
        and len(entry["topics"]) >= 2
        and entry["topics"][0].lower() == topic.lower()
        and int(entry["topics"][1], 16) == proposal_id
    ]


def verify(receipt, governor, executor, proposal_id, winner_topic, batch_topic, batch):
    if int(receipt["status"], 16) != 1 or batch["hybridVoting"].lower() != governor.lower():
        return False
    count = len(batch["calls"])
    if count == 0:
        return False
    batches = matches(receipt, executor, batch_topic, proposal_id)
    winners = matches(receipt, governor, winner_topic, proposal_id)
    return any(len(e["topics"]) == 2 and int(e["data"], 16) == count for e in batches) and any(
        len(e["topics"]) == 3 and int(e["topics"][2], 16) == 0
        and e["data"][2:66] == f"{1:064x}" and e["data"][66:130] == f"{1:064x}"
        for e in winners
    )


def cast(*args):
    return subprocess.check_output(["cast", *args], text=True).strip()


def saved_creation_schedule(chain, governor, sender, transaction):
    """Recover the original vote duration and parent block for a historical creation dry run."""
    tx = json.loads(cast("rpc", "--rpc-url", chain, "eth_getTransactionByHash", transaction))
    selector = cast("sig", "createProposal(bytes,bytes32,uint32,uint8,(address,uint256,bytes)[][],uint256[])")
    if (not tx or tx["from"].lower() != sender.lower() or (tx["to"] or "").lower() != governor.lower()
            or not tx["input"].startswith(selector) or not tx["blockNumber"]):
        sys.exit("Saved transaction must be a mined proposal creation from the expected signer and governor")
    # Third ABI argument, immediately after the title offset and the description hash.
    duration = int(tx["input"][10 + 2 * 64:10 + 3 * 64], 16)
    if not 10 <= duration <= 43200:
        sys.exit("Saved creation has an invalid HybridVoting duration")
    return int(tx["blockNumber"], 16) - 1, duration


def created_id(chain, governor, sender, before, forge_output, transaction=None):
    """Resolve the signed call's event; concurrent proposals may advance the simulated counter."""
    expected = set(re.findall(r"EXPECTED_CALL_HASH (0x[0-9a-fA-F]{64})", forge_output))
    if len(expected) != 1:
        sys.exit("Missing unique expected creation calldata")
    expected_hash = expected.pop().lower()
    topic = cast("keccak", "NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)")
    if transaction is not None:
        receipt = json.loads(cast("rpc", "--rpc-url", chain, "eth_getTransactionReceipt", transaction))
        logs = [event for event in receipt["logs"] if event["address"].lower() == governor.lower()
                and event["topics"] and event["topics"][0].lower() == topic.lower()]
    else:
        query = {"address": governor, "topics": [topic], "fromBlock": hex(int(before) + 1), "toBlock": "latest"}
        logs = json.loads(cast("rpc", "--rpc-url", chain, "eth_getLogs", json.dumps(query)))
    ids = []
    for event in logs:
        tx = json.loads(cast("rpc", "--rpc-url", chain, "eth_getTransactionByHash", event["transactionHash"]))
        if (tx["from"].lower() == sender.lower() and tx["to"].lower() == governor.lower()
                and cast("keccak", tx["input"]).lower() == expected_hash):
            ids.append(int(event["data"][2:66], 16))
    if len(ids) != 1:
        sys.exit("Expected exactly one mined proposal matching signer, governor and reviewed calldata")
    return ids[0]


if __name__ == "__main__" and sys.argv[1] == "--created-id":
    print(created_id(*sys.argv[2:], sys.stdin.read()))
elif __name__ == "__main__" and sys.argv[1] == "--saved-creation-schedule":
    print(*saved_creation_schedule(*sys.argv[2:]))
elif __name__ == "__main__" and sys.argv[1] == "--existing-tx":
    chain, governor, sender, transaction = sys.argv[2:]
    print(created_id(chain, governor, sender, None, sys.stdin.read(), transaction))
elif __name__ == "__main__":
    governor, executor, identifier, winner, batch_topic, path = sys.argv[1:]
    with open(path) as batch_file:
        batch = json.load(batch_file)
    if not verify(json.load(sys.stdin), governor, executor, int(identifier), winner, batch_topic, batch):
        sys.exit("Missing successful governor and executor events for this proposal and batch")
