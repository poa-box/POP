#!/usr/bin/env python3
"""Verify Hyperlane delivery for the installed Poa Arbitrum Hub -> Gnosis Satellite.
Requires archive JSON-RPC endpoints with eth_getLogs and Foundry cast. Read-only.
Exit 0 for the requested check, 2 for undelivered messages in delivery mode, 1 for inconclusive evidence.
Retirement mode requires a frozen route and the three reviewed exceptions. Its report keeps drained=false.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


HUB = "0xb72840b343654eafb2cff7acc4fc6b59e6c3cc71"
SATELLITE = "0x4ad70029a9247d369a5bea92f90840b9ee58ed06"
SOURCE_MAILBOX = "0x979ca5202784112f4738403dbec5d0f3b9daabb9"
DEST_MAILBOX = "0xad09d78f4c6b9da2ae82b1d34107802d380bb74f"
SOURCE, DEST = 42161, 100
# Same-transaction DispatchId/receipt inventory from the 2026-11-24 canonical route review.
BASELINE_HEIGHT = 527_215_385
BASELINE_HASH = "0x4b33f71b573920614056d35d002de47cec7b2f57ccb05d9185b003b134a9ffbd"
BASELINE_ID_DIGEST = "f6f64aeabbfdb2b38bcf57a52105770514af88402504aa0107e6215fe376d32a"


# Fixed dispatch IDs and source transactions for the named retirement ceremony.
RETIREMENTS = {
    "0xbc692f58b1b0d8ee0731a056243f9f91ee37a23b7d9c00524411ef2685335381":
        "0xc61f1bb0b3c1817980f33409f1de05f82b8ce58dca211c3100a944da7defc9f7",
    "0x88ebc17d59b0fe9c7f8cee5071c2a04f673bf63be1cf55e15a9e903258abea94":
        "0x230bdd44c9ba0731fff437a0b6edb4006273a38631e1cadd086c7c6b173e0bd4",
    "0x83bb4226c18564437ea5432c524b33d3184efe9be7cc70ce1f74daeabe7c691a":
        "0xc4a02e6fbaa16c566fc988131e1dc86638ea3e481356e5a171758a10557dd16e",
}


def check(condition, explanation):
    if not condition:
        raise ValueError(explanation)


def cast(command, arg):
    return subprocess.check_output(["cast", command, arg], text=True,
                                   env=dict(os.environ, FOUNDRY_DISABLE_NIGHTLY_WARNING="1")).strip().lower()


def word(value):
    return "0x" + value.removeprefix("0x").lower().zfill(64)


class Chain:
    def __init__(self, url):
        self.url = url

    def rpc(self, method, *params):
        body = json.dumps(dict(id=1, jsonrpc="2.0", method=method, params=params)).encode()
        request = urllib.request.Request(self.url, data=body, headers={
            "Content-Type": "application/json", "User-Agent": "Poa chain verification"
        })
        for attempt in range(5):
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    payload = json.load(response)
                if "error" in payload:
                    message = str(payload["error"]).lower()
                    if attempt < 4 and any(reason in message for reason in (
                        "failed to call backend endpoint", "upstream timeout", "too many requests",
                    )):
                        time.sleep(2 ** attempt)
                        continue
                    raise ValueError(f"{method}: {payload['error']}")
                return payload["result"]
            except (TimeoutError, urllib.error.URLError) as exc:
                status = getattr(exc, "code", None)
                if attempt == 4 or (status and 400 <= status < 500 and status != 429):
                    raise OSError(f"{urllib.parse.urlsplit(self.url).hostname} {method}: {exc}") from exc
                retry_after = getattr(exc, "headers", {}).get("Retry-After", "")
                time.sleep(min(30, int(retry_after)) if retry_after.isdecimal() else 2 ** attempt)

    def block(self, height):
        block = self.rpc("eth_getBlockByNumber", hex(height) if isinstance(height, int) else height, False)
        check(block is not None, f"Missing block {height}")
        return int(block["number"], 16), block["hash"].lower(), int(block["timestamp"], 16)

    def pinned(self, height, block_hash, domain):
        check(int(self.rpc("eth_chainId"), 16) == domain, f"Wrong chain for domain {domain}")
        check(0 <= height <= self.block("finalized")[0], f"Unfinalized block {height}")
        num, actual, timestamp = self.block(height)
        check(num == height and actual == block_hash.lower(), f"Unexpected block hash at {height}")
        return timestamp

    def call(self, target, data, height, words=1):
        result = self.rpc("eth_call", {"to": target, "data": data}, hex(height))
        check(isinstance(result, str) and len(result) == 2 + 64 * words, f"Invalid response from {target}")
        return result.lower()

    def logs(self, address, topics, lo, hi):
        return self.rpc("eth_getLogs", {"address": address, "topics": topics,
                                       "fromBlock": hex(lo), "toBlock": hex(hi)})


def last_block_at(source, pinned, timestamp):
    """Include dispatches after the origin checkpoint through the destination snapshot's timestamp."""
    hi, _, t = source.block("finalized")
    check(t > timestamp, "Cannot close timestamp gap yet. Wait for a later finalized Arbitrum block.")
    lo = pinned
    while lo + 1 < hi:
        mid = (lo + hi) // 2
        if source.block(mid)[2] <= timestamp:
            lo = mid
        else:
            hi = mid
    return lo


def aligned_pins(source, dest):
    """Select closed source and destination snapshots with finality covering their time gap."""
    _, _, source_time = source.block("finalized")
    remote, _, remote_time = dest.block("finalized")
    if remote_time >= source_time:
        remote = last_block_at(dest, 0, source_time - 1)
    remote_header = dest.block(remote)
    origin = last_block_at(source, BASELINE_HEIGHT, remote_header[2])
    return source.block(origin), remote_header


def verify_retirements(messages):
    pending = {m["messageId"]: m["sourceTx"] for m in messages if not m["delivered"]}
    check(pending == RETIREMENTS, "Pending dispatches differ from the three reviewed original transactions")


def reconcile(args):
    source, dest = Chain(args.arbitrum_rpc), Chain(args.gnosis_rpc)
    state = Chain(args.arbitrum_state_rpc) if args.arbitrum_state_rpc else source
    pins = (args.arbitrum_block, args.arbitrum_block_hash, args.gnosis_block, args.gnosis_block_hash)
    if all(pin is None for pin in pins):
        home, remote = aligned_pins(state, dest)
        args.arbitrum_block, args.arbitrum_block_hash, _ = home
        args.gnosis_block, args.gnosis_block_hash, _ = remote
    else:
        check(all(pin is not None for pin in pins), "Supply all four block/hash inputs for an explicit snapshot")
    origin, destination = args.arbitrum_block, args.gnosis_block
    ts = source.pinned(origin, args.arbitrum_block_hash, SOURCE)
    if state is not source:
        state.pinned(origin, args.arbitrum_block_hash, SOURCE)
    td = dest.pinned(destination, args.gnosis_block_hash, DEST)
    check(td >= ts, "Choose a Gnosis snapshot at or after the source snapshot")
    if args.retire_reviewed_three:
        paused = cast("sig", "paused()")
        check(state.call(HUB, paused, origin) == word("1"), "Legacy Hub freeze is absent at the finalized pin")
        check(dest.call(SATELLITE, paused, destination) == word("1"),
              "Legacy Satellite freeze is absent at the finalized pin")
    last = last_block_at(source, origin, td)
    _, last_hash, _ = source.block(last)
    for chain, account, method, expected, at in [
        (state, HUB, "mailbox()", SOURCE_MAILBOX, origin),
        (dest, SATELLITE, "mailbox()", DEST_MAILBOX, destination),
        (dest, SATELLITE, "hubDomain()", hex(SOURCE), destination),
        (dest, SATELLITE, "hubAddress()", HUB, destination),
        (state, SOURCE_MAILBOX, "localDomain()", hex(SOURCE), origin),
        (dest, DEST_MAILBOX, "localDomain()", hex(DEST), destination),
    ]:
        check(chain.call(account, cast("sig", method), at) == word(expected), f"Wrong {account} {method}")
    # Keep a historical registration valid if the owner suspended or removed the route during a freeze.
    satellite_count = int(state.call(HUB, cast("sig", "satelliteCount()"), origin), 16)
    read_satellite = cast("sig", "satellites(uint256)")
    registered = False
    for index in range(satellite_count):
        config = state.call(HUB, read_satellite + format(index, "064x"), origin, words=3)
        if config[:130] == word(hex(DEST)) + word(SATELLITE)[2:]:
            registered = True
            break
    check(registered, "Hub never registered the expected Gnosis receiver at this checkpoint")

    dispatch = cast("keccak", "Dispatch(address,uint32,bytes32,bytes)")
    dispatch_id = cast("keccak", "DispatchId(bytes32)")
    process = cast("keccak", "Process(uint32,bytes32,address)")
    process_id = cast("keccak", "ProcessId(bytes32)")
    delivered = cast("sig", "delivered(bytes32)")
    processed_at = cast("sig", "processedAt(bytes32)")
    topics = [dispatch, word(HUB), word(hex(DEST)), word(SATELLITE)]

    def scan(interval):
        lo, hi = interval
        try:
            matches = source.logs(SOURCE_MAILBOX, topics, lo, hi)
            # Fail closed on likely capped responses. Splitting also accommodates provider span limits.
            check(isinstance(matches, list), "Invalid eth_getLogs response")
            check(len(matches) < 1000, "Result limit may truncate the source response")
        except ValueError as exc:
            reason = str(exc).lower()
            if lo == hi or not any(hint in reason for hint in (
                    "block range", "block span", "too many", "limit exceeded", "result limit", "more than",
                    "response size", "query returned", "limited to", "maximum block", "range too large")):
                raise
            mid = (lo + hi) // 2
            return scan((lo, mid)) + scan((mid + 1, hi))
        for log in matches:
            check(lo <= int(log["blockNumber"], 16) <= hi, "Provider returned log outside requested interval")
        return matches

    check(args.chunk_size > 0, "Chunk size must be positive")
    ranges = [(lo, min(lo + args.chunk_size - 1, last)) for lo in range(0, last + 1, args.chunk_size)]
    with ThreadPoolExecutor(max_workers=4) as pool:
        events = [log for group in pool.map(scan, ranges) for log in group]
    events.sort(key=lambda event: (int(event["blockNumber"], 16), int(event["logIndex"], 16)))

    def message(event):
        check(not event.get("removed", False) and event["address"].lower() == SOURCE_MAILBOX
              and event["topics"] == topics, "Unexpected dispatch source or topics")
        data = bytes.fromhex(event["data"][2:])
        check(len(data) >= 64 and int.from_bytes(data[:32], "big") == 32, "Malformed dispatch ABI")
        size = int.from_bytes(data[32:64], "big")
        check(size >= 77 and len(data) == 64 + 32 * ((size + 31) // 32), "Malformed dispatch extent")
        raw = data[64:64 + size]
        check(int.from_bytes(raw[5:9], "big") == SOURCE and "0x" + raw[9:41].hex() == word(HUB)
              and int.from_bytes(raw[41:45], "big") == DEST and "0x" + raw[45:77].hex() == word(SATELLITE),
              "Header differs from indexed dispatch")
        mid = cast("keccak", "0x" + raw.hex())
        src_block = int(event["blockNumber"], 16)
        pairs = source.logs(SOURCE_MAILBOX, [dispatch_id, mid], src_block, src_block)
        check(len(pairs) == 1 and not pairs[0].get("removed", False)
              and pairs[0]["address"].lower() == SOURCE_MAILBOX and pairs[0]["topics"] == [dispatch_id, mid]
              and int(pairs[0]["blockNumber"], 16) == src_block
              and pairs[0]["blockHash"] == event["blockHash"]
              and pairs[0]["transactionHash"] == event["transactionHash"], "Missing matching source DispatchId")
        status = int(dest.call(DEST_MAILBOX, delivered + mid[2:], destination), 16)
        check(status in (0, 1), "Invalid delivered(bytes32) value")
        result = dict(messageId=mid, sourceTx=event["transactionHash"], sourceBlock=src_block, delivered=bool(status))
        if status:
            height = int(dest.call(DEST_MAILBOX, processed_at + mid[2:], destination), 16)
            check(0 < height <= destination, "Invalid mailbox processedAt")
            ids = dest.logs(DEST_MAILBOX, [process_id, mid], height, height)
            check(len(ids) == 1 and not ids[0].get("removed", False) and ids[0]["address"].lower() == DEST_MAILBOX
                  and ids[0]["topics"] == [process_id, mid] and int(ids[0]["blockNumber"], 16) == height,
                  "Missing destination ProcessId")
            tx = ids[0]["transactionHash"]
            receipt = dest.rpc("eth_getTransactionReceipt", tx)
            check(isinstance(receipt, dict), f"Missing historical destination receipt {tx}")
            check(receipt["status"] == "0x1" and receipt["transactionHash"] == tx
                  and receipt["blockHash"] == ids[0]["blockHash"] and int(receipt["blockNumber"], 16) == height
                  and any(log["address"].lower() == DEST_MAILBOX and log["topics"] == [process_id, mid]
                          for log in receipt["logs"])
                  and any(log["address"].lower() == DEST_MAILBOX and log["topics"] ==
                          [process, word(hex(SOURCE)), word(HUB), word(SATELLITE)] for log in receipt["logs"]),
                  "Unconfirmed destination delivery receipt")
            result.update(destinationTx=tx, destinationBlock=height)
        return result

    with ThreadPoolExecutor(max_workers=4) as pool:
        messages = list(pool.map(message, events))
    ids = [r["messageId"] for r in messages]
    check(len(ids) == len(set(ids)), "Duplicate message ID in source scan")
    if last >= BASELINE_HEIGHT:
        check(source.block(BASELINE_HEIGHT)[1] == BASELINE_HASH, "Historical route checkpoint changed")
        historical = [bytes.fromhex(msg["messageId"][2:]) for msg in messages if msg["sourceBlock"] <= BASELINE_HEIGHT]
        check(hashlib.sha256(b"".join(historical)).hexdigest() == BASELINE_ID_DIGEST,
              "Historical message set differs from the independently reconciled source receipt inventory")
    if args.retire_reviewed_three:
        verify_retirements(messages)
    pending = [r["messageId"] for r in messages if not r["delivered"]]
    check(source.block(last)[1] == last_hash and source.block(origin)[1] == args.arbitrum_block_hash.lower()
          and dest.block(destination)[1] == args.gnosis_block_hash.lower(), "Pinned block changed during read")
    return dict(drained=not pending, sourceBlock=origin, sourceBlockHash=args.arbitrum_block_hash.lower(),
                sourceTimestamp=ts, destinationBlock=destination, destinationBlockHash=args.gnosis_block_hash.lower(),
                destinationTimestamp=td, sourceDomain=SOURCE, destinationDomain=DEST, hub=HUB, satellite=SATELLITE,
                sourceMailbox=SOURCE_MAILBOX, destinationMailbox=DEST_MAILBOX, scannedFromSourceBlock=0,
                scannedThroughSourceBlock=last, scannedThroughSourceBlockHash=last_hash, messageIds=ids,
                pendingIds=pending, messages=messages)


def publish(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
        json.dump(value, f, indent=2)
        f.write("\n")
    Path(f.name).replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="Omit all block and hash arguments to select aligned finalized snapshots.")
    parser.add_argument("--arbitrum-block", type=int)
    parser.add_argument("--gnosis-block", type=int)
    parser.add_argument("--arbitrum-block-hash")
    parser.add_argument("--gnosis-block-hash")
    parser.add_argument("--retire-reviewed-three", action="store_true",
                        help="Require both freezes and exactly the three reviewed undelivered commands.")
    parser.add_argument("--arbitrum-rpc", default=os.getenv("ARBITRUM_RPC_URL", "https://arb1.arbitrum.io/rpc"))
    parser.add_argument("--arbitrum-state-rpc", default=os.getenv("ARBITRUM_ARCHIVE_STATE_RPC_URL"),
                        help="Optional alternate archive for historical eth_call. Validated against the same source pin.")
    parser.add_argument("--gnosis-rpc", default=os.getenv("GNOSIS_RPC_URL", "https://rpc.gnosischain.com"))
    parser.add_argument("--chunk-size", type=int, default=10_000_000)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        # Invalidate a previous success before starting. Failed or interrupted runs cannot leave a stale approval.
        publish(args.output, {"drained": False, "status": "inconclusive"})
        report = reconcile(args)
        publish(args.output, report)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
        print(f"Queue verification inconclusive: {exc}", file=sys.stderr)
        return 1
    print(f"Verified {len(report['messageIds'])} dispatches; {len(report['pendingIds'])} undelivered.")
    if args.retire_reviewed_three:
        print("Both freezes verified. Retirement inventory only; delivery status remains unchanged.")
        return 0
    return 0 if report["drained"] else 2


if __name__ == "__main__":
    sys.exit(main())
