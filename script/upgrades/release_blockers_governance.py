"""Canonical governance and cash-out release gates; every contract call runs on a pinned fork."""
import hashlib
import json
import os
from pathlib import Path
import re

from verify_legacy_route_queue import Chain


SCRIPT = "script/upgrades/RehearseGovernanceBlockers.s.sol:"
BASE = "script/upgrades/UpgradeCashOutRelaySecurity.s.sol:"
BASE_RELAY = "0xA65414A21dc114199cAfD7c6c3ed99488Eb9eFE5"
BASE_PREVIOUS = "0x495d73811Fbc4072A3ab46A2c271C1556501bEa4"
BASE_HASH = "0x180a4f3691bc5e75aea4c1b125eede0af6ae426ff605b1a6b5a7cfa92b47dc90"
BASE_ENV = {"RELAY_ADDRESS": BASE_RELAY, "CASHOUT_PREDECESSOR": BASE_PREVIOUS, "CASHOUT_PREDECESSOR_HASH": BASE_HASH}
TARGET_KEYS = ("HANDOFF_TARGET", "HANDOFF_TARGET_RUNTIME_HASH", "HANDOFF_TIMELOCK", "HANDOFF_PROPOSER",
               "HANDOFF_CANCELLER", "HANDOFF_DELAY", "HANDOFF_TIMELOCK_RUNTIME_HASH", "HANDOFF_PROBE_CALL",
               "HANDOFF_PROBE_RETURN_HASH", "HANDOFF_PROBE_READ", "HANDOFF_PROBE_BEFORE_HASH",
               "HANDOFF_PROBE_AFTER_HASH", "HANDOFF_AUTHORITY_REVIEW_FILE", "HANDOFF_AUTHORITY_REVIEW_HASH")


def metric(output, name):
    matches = re.findall(r"^\s*" + re.escape(name) + r"\s+(\d+)\s*$", output, re.MULTILINE)
    if len(matches) != 1:
        raise ValueError(f"Missing or ambiguous {name} in fork output")
    return int(matches[0])


def fleet(ctx, chain):
    ctx.require_plan()
    output = ctx.forge("governors-" + chain, SCRIPT + "RehearseGovernorFleet", chain,
                       args=["--sig", "run(string,bytes32)", ctx.plan, ctx.digest]).stdout
    counts = {k: metric(output, k) for k in ("Organizations", "AffectedGovs", "MissingAuthorities",
              "MissingWitnesses", "InvalidElectorates", "UnfinalizedBinding", "ClosedWithoutVotes", "PendingBinding", "ActiveDirectGovernors")}
    if counts["UnfinalizedBinding"] != counts["ClosedWithoutVotes"] + counts["PendingBinding"]:
        raise ValueError("Incomplete binding ballot classification")
    retired = metric(output, "RetiredVerified")
    detail = (f"{counts['Organizations']} orgs, {counts['AffectedGovs']} affected governors, "
              f"{retired} historical retirements verified before and after upgrade, "
              f"{counts['MissingAuthorities']} active governors missing matching authorities, "
              f"{counts['MissingWitnesses']} missing witness lists, {counts['InvalidElectorates']} invalid electorates, "
              f"{counts['UnfinalizedBinding']} unfinalized binding proposals ({counts['ClosedWithoutVotes']} closed "
              f"without votes, {counts['PendingBinding']} requiring reconciliation) and "
              f"{counts['ActiveDirectGovernors']} active Direct governors needing a voter proof.")
    actions = []
    if counts["PendingBinding"]:
        actions.append("Reconcile the listed binding proposals that remain unresolved before switching the shared voting roots.")
    if counts["MissingAuthorities"]:
        actions.append("Resolve the missing authorities for affected organizations or obtain their authorized pins.")
    if counts["MissingWitnesses"] or counts["InvalidElectorates"]:
        actions.append("Repeat the electorate check with eligible CUTOVER_WITNESSES_<governor>.")
    if counts["ActiveDirectGovernors"]:
        actions.append("Verify voter control for the active Direct governors.")
    if actions:
        ctx.blocked(detail + " " + " ".join(actions))
    return detail + " Candidate voting dependencies and membership were evaluated on the fork."


def home(ctx):
    out = ctx.forge("home-custody-ballot", SCRIPT + "RehearseArbitrumTargetHandoff", "arbitrum",
                    args=["--sig", "rehearseHome()"]).stdout
    pairs = [re.findall(r"^\s*" + k + r"\s+(0x[0-9a-fA-F]{40})\s*$", out, re.MULTILINE)
             for k in ("HomeOwner", "HomeNominee")]
    if any(len(m) != 1 for m in pairs):
        raise ValueError("Missing or ambiguous Hub custody observations")
    observed = f"Hub owner {pairs[0][0]}, pending owner {pairs[1][0]}. "
    if metric(out, "HomeReady"):
        return observed + "The deployed, reviewed home controller and its real governance scheduling path passed."
    ctx.blocked(observed + "The governance/timelock path passed on the fork. Complete the actual nomination "
                "and acceptance under the approved custody policy. Set HOME_TIMELOCK, HOME_CANCELLER, HOME_DELAY "
                "and HOME_TIMELOCK_RUNTIME_HASH to verify a deployed controller.")


def target(ctx):
    ctx.require_pin("arbitrum")
    missing = [k for k in TARGET_KEYS if not os.getenv(k)]
    if missing:
        ctx.blocked("External Arbitrum Ownable2Step protocol handoff needs a deployed reviewed timelock and an "
                    "exact state-changing admin probe. Missing " + ", ".join(missing) + ". For a different chain, "
                    "role-admin or proxy-admin target, perform its own target-specific custody rehearsal.")
    if os.environ["HANDOFF_TARGET"].lower() == "0xb72840b343654eafb2cff7acc4fc6b59e6c3cc71":
        raise ValueError("The canonical Poa Hub belongs to the home custody gate. Supply the intended external protocol.")
    raw = Path(os.environ["HANDOFF_AUTHORITY_REVIEW_FILE"]).read_bytes()
    if "0x" + hashlib.sha256(raw).hexdigest() != os.environ["HANDOFF_AUTHORITY_REVIEW_HASH"].lower():
        raise ValueError("Target authority review differs from its approved SHA-256")
    review = json.loads(raw)
    for key, expected in (("target", os.environ["HANDOFF_TARGET"]), ("timelock", os.environ["HANDOFF_TIMELOCK"]),
                          ("arbitrumBlockHash", ctx.pins["arbitrum"]["hash"]),
                          ("runtimeHash", os.environ["HANDOFF_TARGET_RUNTIME_HASH"])):
        if review.get(key, "").lower() != expected.lower():
            raise ValueError("Wrong target custody inventory " + key)
    if (review.get("custodyModel") != "direct-ownable2step" or review.get("otherPrivilegedAccounts") != []
            or os.environ["HANDOFF_PROBE_CALL"][:10].lower() not in review.get("reviewedAdminSelectors", [])):
        ctx.blocked("The supplied authority inventory does not attest sole direct ownership for this admin action. "
                    "Reconcile every other privileged account, delegate, proxy and upgrade path first.")
    out = ctx.forge("external-custody-ballot", SCRIPT + "RehearseArbitrumTargetHandoff", "arbitrum",
                    args=["--sig", "rehearseTarget()"]).stdout
    if metric(out, "TargetNeedsHandoff"):
        ctx.blocked("The acceptance and checked target change passed on a fork. The live target still needs "
                    "its authorized nomination, governance vote and timelock execution.")
    return "Existing target ownership, timelock policy, real Poa scheduling ballot and target state change verified."


def transmitter(ctx):
    out = ctx.forge("base-transmitter", SCRIPT + "RehearseBaseTransmitter", "base", env=BASE_ENV).stdout
    if metric(out, "CorrectionRequired"):
        ctx.blocked("The live Base relay pointed to its TokenMessenger. The owner's UUPS upgrade and transmitter "
                    "correction both passed in one fork. After settling legacy orders, submit the reviewed "
                    "correction and verify the configured transmitter before new CCTP intake.")
    return "The relay pointed to Circle's verified v1 transmitter and the storage-preserving UUPS upgrade passed."


def verify_receipt(ctx, chain, tx_hash):
    endpoint = Chain(ctx.rpc[chain])
    receipt = endpoint.rpc("eth_getTransactionReceipt", tx_hash)
    if not receipt or receipt.get("transactionHash", "").lower() != tx_hash.lower() or receipt.get("status") != "0x1":
        raise ValueError(f"Missing successful {chain} receipt for {tx_hash}")
    height = int(receipt["blockNumber"], 16)
    if height > ctx.pins[chain]["block"] or endpoint.block(height)[1] != receipt["blockHash"].lower():
        raise ValueError(f"{chain} receipt for {tx_hash} is outside the pinned canonical history")
    return receipt


def signature(ctx, name):
    return ctx.command("cashout-selector", ["cast", "sig", name]).stdout.strip().lower()


def event(ctx, name):
    return ctx.command("cashout-event", ["cast", "keccak", name]).stdout.strip().lower()


def reviewed_inventory(ctx):
    # Data from the bridge's off-chain systems must be supplied by the operator. A digest alone cannot
    # prove anything about orders still in flight. Recompute the approved digest and bind both pins.
    file, approved = os.getenv("CASHOUT_RECONCILIATION_FILE"), os.getenv("CASHOUT_RECONCILIATION_HASH")
    if not file or not approved:
        ctx.blocked("Supply CASHOUT_RECONCILIATION_FILE with the reviewed order inventory and its approved "
                    "CASHOUT_RECONCILIATION_HASH after freezing intake and retries on the source.")
    raw = Path(file).read_bytes()
    actual = "0x" + hashlib.sha256(raw).hexdigest()
    if actual != approved.lower():
        raise ValueError("Cash-out inventory differs from its approved SHA-256")
    evidence = json.loads(raw)
    for network, key in (("arbitrum", "arbitrumBlockHash"), ("base", "baseBlockHash")):
        ctx.require_pin(network)
        if evidence.get(key, "").lower() != ctx.pins[network]["hash"].lower():
            raise ValueError(f"Cash-out evidence belongs to a different {network} snapshot")
    if (evidence.get("relay", "").lower() != BASE_RELAY.lower() or evidence.get("intakeAndRetriesFrozen") is not True
            or not isinstance(evidence.get("orders"), list)):
        raise ValueError("Cash-out inventory must identify the canonical relay, a confirmed freeze and an orders list")
    ids = set()
    for row in evidence["orders"]:
        if not isinstance(row, dict) or not re.fullmatch(r"0x[0-9a-fA-F]{64}", str(row.get("sourceTx", ""))):
            raise ValueError("Invalid source order record")
        key = row.get("orderId")
        if not isinstance(key, str) or not key or key in ids:
            raise ValueError("Missing or duplicate cash-out order ID")
        ids.add(key)
        if row.get("outcome") not in ("settled", "refunded"):
            ctx.blocked("Legacy cash-out order " + key + " is unresolved. Reconcile it before upgrading.")
        terminal_chain = row.get("terminalChain")
        if (terminal_chain not in ("base", "arbitrum") or (row["outcome"] == "settled" and terminal_chain != "base")
                or not re.fullmatch(r"0x[0-9a-fA-F]{64}", str(row.get("terminalTx", "")))):
            raise ValueError("Terminal cash-out chain or receipt missing for " + key)
        source = verify_receipt(ctx, "arbitrum", row["sourceTx"])
        terminal = verify_receipt(ctx, terminal_chain, row["terminalTx"])
        # Legacy completeCashOut used keccak256(raw Circle message) as the indexed relay request ID.
        if row.get("route") != "cctp-v1" or row.get("outcome") != "settled":
            raise ValueError("Manual protocol-specific receipt matching is required for order " + key)
        transmitter = Chain(ctx.rpc["arbitrum"]).call("0x19330d10D9Cc8751218eaf51E8885D058642E08A",
                signature(ctx, "localMessageTransmitter()"), ctx.pins["arbitrum"]["block"])[-40:]
        msent = event(ctx, "MessageSent(bytes)")
        deposit = event(ctx, "CashOutDeposited(address,bytes32,uint256,bytes32)")
        emitted = [log for log in source["logs"] if log["address"].lower() == "0x" + transmitter and
                   log["topics"] == [msent]]
        def matches_message(log):
            data = bytes.fromhex(log["data"][2:])
            if len(data) < 64 or int.from_bytes(data[:32], "big") != 32:
                return False
            size = int.from_bytes(data[32:64], "big")
            if size < 116 or len(data) != 64 + 32 * ((size + 31) // 32):
                return False
            message = data[64:64 + size]
            return ctx.command("cashout-message-id", ["cast", "keccak", "0x" + message.hex()]).stdout.strip().lower() == key.lower()
        if not any(matches_message(log) for log in emitted) or not any(
                log["address"].lower() == BASE_RELAY.lower() and len(log["topics"]) == 3
                and log["topics"][0] == deposit and log["topics"][2].lower() == key.lower()
                for log in terminal["logs"]):
            raise ValueError("Source Circle message and Base relay deposit do not match order " + key)
    return actual


def cashout_orders(ctx):
    ctx.require_pin("base")
    if not (os.getenv("CASHOUT_RECONCILIATION_FILE") and os.getenv("CASHOUT_RECONCILIATION_HASH")):
        guard = ctx.forge("base-missing-inventory", BASE + "SimBase", "base", allowed=(0, 1),
                          env={**BASE_ENV, "CASHOUT_RECONCILIATION_HASH": "0x" + "00" * 32})
        if guard.returncode == 0 or "reconciliation required" not in guard.stdout:
            raise ValueError("Base upgrade did not reject missing reconciliation with its expected reason")
    digest = reviewed_inventory(ctx)
    ctx.forge("base-attested-upgrade", BASE + "SimBase", "base", env={**BASE_ENV, "CASHOUT_RECONCILIATION_HASH": digest})
    return "The supplied operator-reviewed inventory matched both pins and the attested upgrade passed on the fork."


def provider(ctx):
    ctx.require_pin("base")
    file = os.getenv("CASHOUT_PROVIDER_VERIFICATION_FILE")
    digest = os.getenv("CASHOUT_PROVIDER_VERIFICATION_HASH")
    if not file or not digest:
        ctx.blocked("Funded bridge activation needs provider callback evidence. Supply "
                    "CASHOUT_PROVIDER_VERIFICATION_FILE and its approved SHA-256 in CASHOUT_PROVIDER_VERIFICATION_HASH.")
    raw = Path(file).read_bytes()
    if "0x" + hashlib.sha256(raw).hexdigest() != digest.lower():
        raise ValueError("Provider evidence differs from its approved SHA-256")
    supplied = json.loads(raw)
    if supplied.get("baseBlockHash", "").lower() != ctx.pins["base"]["hash"].lower():
        raise ValueError("Provider evidence belongs to another Base snapshot")
    for key in ("executor", "callbackRecipient", "verifier"):
        if not re.fullmatch(r"0x[0-9a-fA-F]{40}", str(supplied.get(key))) or int(supplied[key], 16) == 0:
            raise ValueError("Missing or invalid provider " + key)
    if not re.fullmatch(r"0x[0-9a-fA-F]{64}", str(supplied.get("callbackTx"))):
        raise ValueError("Missing provider callback transaction")
    rpc = Chain(ctx.rpc["base"])
    receipt = verify_receipt(ctx, "base", supplied["callbackTx"])
    executor, recipient = supplied["executor"].lower(), supplied["callbackRecipient"].lower()
    trace = rpc.rpc("debug_traceTransaction", supplied["callbackTx"], {"tracer": "callTracer"})
    def walk(frame):
        if frame.get("error"):
            return
        yield frame
        for child in frame.get("calls", []):
            yield from walk(child)
    selector = "0x6c83392d"
    frames = list(walk(trace))
    callbacks = [f for f in frames if f.get("type") == "CALL" and f.get("from", "").lower() == executor
                 and f.get("to", "").lower() == recipient and f.get("input", "").startswith(selector)
                 and int(f.get("value", "0x0"), 16) == 0]
    if len(callbacks) != 1:
        raise ValueError("Cannot establish the exact funded provider callback in the successful transaction trace")
    args = bytes.fromhex(callbacks[0]["input"][10:])
    def value_at(offset):
        if offset < 0 or offset + 32 > len(args) or offset % 32:
            raise ValueError("Malformed provider callback ABI")
        return int.from_bytes(args[offset:offset+32], "big")
    amounts, tokens, envelope = [value_at(pos) for pos in (32, 64, 96)]
    usdc = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
    amount = value_at(amounts + 32)
    if (not value_at(0) or value_at(amounts) != 1 or value_at(tokens) != 1 or value_at(tokens+32) != int(usdc, 16)
            or not amount or not value_at(envelope) or envelope + 32 + value_at(envelope) > len(args)):
        raise ValueError("Historical callback does not match a single funded USDC delivery with an envelope")
    approval_call = "0x095ea7b3" + format(int(recipient, 16), "064x") + format(amount, "064x")
    if not any(f.get("type") == "CALL" and f.get("from", "").lower() == executor
               and f.get("to", "").lower() == usdc and f.get("input", "").lower() == approval_call
               for f in frames[:frames.index(callbacks[0])]):
        raise ValueError("The executor did not approve the callback recipient before invoking it")
    if (not re.fullmatch("0x[0-9a-fA-F]{40}", str(supplied.get("expectedAdapter")))
            or not re.fullmatch("0x[0-9a-fA-F]{40}", str(supplied.get("probeDepositor")))
            or not re.fullmatch("0x6c83392d(?:[0-9a-fA-F]{2})+", str(supplied.get("signedProbeCalldata")))):
        raise ValueError("Missing verifier-signed delivery for the reviewed adapter, depositor and funded executor")
    approval = event(ctx, "Approval(address,address,uint256)")
    if not any(log["address"].lower() == usdc and len(log["topics"]) == 3 and log["topics"][0] == approval
               and int(log["topics"][1],16) == int(executor,16) and int(log["topics"][2],16) == int(recipient,16)
               and int(log["data"],16) == amount for log in receipt["logs"]):
        raise ValueError("The provider receipt lacks the exact matching USDC approval")
    reconciliation = reviewed_inventory(ctx)
    inventory = json.loads(Path(os.environ["CASHOUT_RECONCILIATION_FILE"]).read_text())
    ids = [row["orderId"] for row in inventory["orders"]]
    encoded = ctx.command("bridge-legacy-ids", ["cast","abi-encode","f(bytes32[])", "[" + ",".join(ids) + "]"]).stdout.strip()
    ctx.forge("base-funded-adapter", SCRIPT+"RehearseVerifiedCashOutAdapter", "base",
              env={**BASE_ENV, "CASHOUT_PROVIDER_VERIFICATION_HASH":digest, "CASHOUT_RECONCILIATION_HASH":reconciliation,
                   "CASHOUT_BRIDGE_EXECUTOR":executor, "CASHOUT_EXECUTOR_CODE_HASH":supplied["executorCodeHash"],
                   "CASHOUT_BRIDGE_VERIFIER":supplied["verifier"], "CASHOUT_PROVIDER_CALLBACK_SELECTOR":selector,
                   "CASHOUT_HISTORICAL_IDS":encoded, "CASHOUT_EXPECTED_ADAPTER":supplied["expectedAdapter"],
                   "CASHOUT_PROBE_DEPOSITOR":supplied["probeDepositor"],
                   "CASHOUT_PROVIDER_SIGNED_CALLBACK":supplied["signedProbeCalldata"]})
    return "Verified the historical approval and callback trace. The signed delivery through the installed fork adapter settled in escrow."


def run_governance(ctx):
    for chain in ("arbitrum", "gnosis"):
        ctx.check("governor-fleet-" + chain, lambda chain=chain: fleet(ctx, chain))
    ctx.check("home-custody", lambda: home(ctx))
    ctx.check("external-target-custody", lambda: target(ctx))
    ctx.check("base-cctp-transmitter", lambda: transmitter(ctx))
    ctx.check("base-legacy-orders", lambda: cashout_orders(ctx))
    ctx.check("base-funded-bridge", lambda: provider(ctx))
