"""Fork rehearsals and activation gates for the installed wrappers and Paymaster beacons."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from decimal import Decimal
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

from verify_legacy_route_queue import Chain, cast

UPGRADES = Path(__file__).resolve().parent
DEFAULT_BACKING = UPGRADES.parent / "config/paymaster-backing-snapshots.json"
REVIEWED_BACKING_SHA256 = "b0e50f47a65de896e787580d972cf851bac358ae28200100ec363e4f6c6ad03a"
FORK_SNAPSHOTS = UPGRADES.parent / "config/protocol-security-fork-snapshots.json"
REVIEWED_FORK_SHA256 = "d1b64f0a4ca556e402a1862603fcac2aca8f69053befbae64ae072836d663100"
ROUTE = "script/upgrades/UpgradeProtocolRoute.s.sol:"
PAYMASTER = "script/upgrades/RehearsePaymasterBacking.s.sol:RehearsePaymasterBacking"
ADMIN = "0xa6f4d9f44dd980b7168d829d5f74c2b00a46b2c9"
ZERO = "0x" + "00" * 20
NETWORKS = {"arbitrum": (42161, "ETH"), "gnosis": (100, "xDAI")}


def require(ok, explanation):
    if not ok:
        raise ValueError(explanation)


def constructor(directory, chain_id, expected):
    file = directory / "UpgradeProtocolRoute.s.sol" / str(chain_id) / "dry-run/run-latest.json"
    run = json.loads(file.read_text())
    require(len(run["transactions"]) == 1 and not run.get("receipts"), "expected one dry-run constructor")
    tx = run["transactions"][0]
    require(tx["transactionType"] == "CREATE" and tx["contractName"] == expected and tx["hash"] is None,
            "unexpected staging transaction")
    data = tx["transaction"]
    require(data["from"].lower() == ADMIN and data.get("to") is None and int(data["value"], 16) == 0
            and int(data["chainId"], 16) == chain_id, "unexpected staging signer, recipient, value or chain")
    return {key: data[key] for key in ("from", "gas", "nonce", "value", "input")}, tx["contractAddress"].lower()


def local_rpc(port, method, *params):
    # No proxy, redirect or caller-supplied URL can route local impersonation to a remote chain.
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=45)
    try:
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
        client.request("POST", "/", body, {"Content-Type": "application/json"})
        response = client.getresponse()
        require(response.status == 200, "local Anvil RPC unavailable")
        data = json.load(response)
        if "error" in data:
            raise RuntimeError(f"local Anvil {method}: {data['error']}")
        return data["result"]
    finally:
        client.close()


@contextmanager
def staged_home(ctx, tx, expected):
    pin = ctx.pins["arbitrum"]
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    node = subprocess.Popen(["anvil", "--host", "127.0.0.1", "--port", str(port), "--silent",
                             "--chain-id", "42161", "--fork-url", ctx.rpc["arbitrum"],
                             "--fork-block-number", str(pin["block"])],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            if node.poll() is not None:
                raise RuntimeError("private fork failed to start")
            try:
                version = local_rpc(port, "web3_clientVersion")
                break
            except OSError:
                time.sleep(0.2)
        else:
            raise RuntimeError("private fork did not become ready")
        require("anvil" in version.lower() and int(local_rpc(port, "eth_chainId"), 16) == 42161
                and local_rpc(port, "eth_getBlockByNumber", "latest", False)["hash"].lower() == pin["hash"].lower(),
                "private fork does not match the reviewed Arbitrum header")
        local_rpc(port, "anvil_impersonateAccount", ADMIN)
        tx_hash = local_rpc(port, "eth_sendTransaction", tx)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            receipt = local_rpc(port, "eth_getTransactionReceipt", tx_hash)
            if receipt:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("local constructor receipt unavailable")
        require(receipt["status"] == "0x1" and receipt["contractAddress"].lower() == expected,
                "local home constructor failed or returned a different address")
        local_rpc(port, "anvil_stopImpersonatingAccount", ADMIN)
        yield f"http://127.0.0.1:{port}", int(receipt["blockNumber"], 16)
    finally:
        node.terminate()
        try:
            node.wait(timeout=10)
        except subprocess.TimeoutExpired:
            node.kill()
            node.wait()


def route_environment(ctx):
    for chain in NETWORKS:
        ctx.require_pin(chain)
    return {"ROUTE_HOME_RPC": ctx.rpc["arbitrum"], "ROUTE_REMOTE_RPC": ctx.rpc["gnosis"],
            "ROUTE_HOME_BLOCK": str(ctx.pins["arbitrum"]["block"]),
            "ROUTE_REMOTE_BLOCK": str(ctx.pins["gnosis"]["block"])}


def stage_wrappers(ctx):
    env = route_environment(ctx)
    directory = Path(tempfile.mkdtemp(dir=ctx.out, prefix="wrapper-dry-runs-")).resolve()
    env["FOUNDRY_BROADCAST"] = str(directory)
    ctx.forge("stage-home-wrapper", ROUTE + "StageProtocolRoute", "arbitrum", env=env)
    tx, home = constructor(directory, 42161, "PoaManagerHub")
    with staged_home(ctx, tx, home) as (local, block):
        env.update(ROUTE_NEW_HOME=home, ROUTE_HOME_RPC=local, ROUTE_HOME_BLOCK=str(block))
        ctx.forge("stage-remote-wrapper", ROUTE + "StageProtocolRoute", "gnosis", env=env)
    _, remote = constructor(directory, 100, "PoaManagerSatellite")
    return f"Both constructor transactions simulated. Gnosis verified home {home} on the private fork; remote {remote}."


def simulate_route(ctx):
    env = dict(route_environment(ctx), ROUTE_NEW_HOME=ZERO, ROUTE_NEW_REMOTE=ZERO)
    ctx.forge("route-fork", ROUTE + "RehearseProtocolRoute", env=env)
    return "Both manager transfers, the home nomination, fee-quoted dispatch and mailbox-boundary delivery passed on forks."


def check_queue(ctx):
    env = route_environment(ctx)
    home, remote = ctx.pins["arbitrum"], ctx.pins["gnosis"]
    report_file = ctx.scratch / "legacy-route.json"
    args = [sys.executable, "-B", str(UPGRADES / "verify_legacy_route_queue.py"),
            "--arbitrum-block", str(home["block"]), "--arbitrum-block-hash", home["hash"],
            "--gnosis-block", str(remote["block"]), "--gnosis-block-hash", remote["hash"],
            "--arbitrum-rpc", ctx.logs_rpc, "--arbitrum-state-rpc", ctx.rpc["arbitrum"],
            "--gnosis-rpc", ctx.rpc["gnosis"], "--output", str(report_file)]
    scan = ctx.command("scan-legacy-queue", args, allowed=(0, 2), timeout=900)
    raw = report_file.read_bytes()
    shutil.copyfile(report_file, ctx.out / "legacy-route.json")
    report = json.loads(raw)
    pending = report["pendingIds"]
    require(report["sourceBlockHash"].lower() == home["hash"].lower()
            and report["destinationBlockHash"].lower() == remote["hash"].lower()
            and report["drained"] is (not pending) and (scan.returncode == 2) == bool(pending),
            "inconsistent queue scan result")
    verify = ctx.forge("route-prepare", ROUTE + "PrepareProtocolRoute",
                       args=["--sig", "run(string,bytes32)", str(report_file), "0x"+hashlib.sha256(raw).hexdigest()],
                       env=env, allowed=(0, 1))
    if pending:
        require(verify.returncode != 0 and "Error: script failed: legacy route not drained" in verify.stdout,
                "preparation failed to reject the verified undelivered message set")
        ctx.blocked(f"{len(pending)} of {len(report['messageIds'])} legacy messages undelivered. "
                    "Preparation rejected the cutover. Review the pending IDs in legacy-route.json for settlement "
                    "or a separately authorized retirement; keep the receiver available during reconciliation.")
    if verify.returncode:
        for guard in ("stage both wrappers first", "source freeze"):
            if "Error: script failed: "+guard in verify.stdout:
                ctx.blocked("Mailbox queue drained. Cutover preparation still requires both reviewed staged wrappers "
                            "and a finalized source freeze. "+guard+".")
        raise ValueError("queue drained but cutover preparation could not be verified")
    return f"All {len(report['messageIds'])} deliveries and the unsigned cutover preparation verified."


def registered_since(rpc, pin, baseline, chain_id):
    chain = Chain(rpc)
    chain.pinned(baseline["blockNumber"], baseline["blockHash"], chain_id)
    chain.pinned(pin["block"], pin["hash"], chain_id)
    proxy = baseline["proxy"].lower()
    topic = cast("keccak", "OrgRegistered(bytes32,uint256,uint256)")
    ids = set(baseline["orgIds"])
    def window(lo, hi):
        try:
            logs = chain.logs(proxy, [topic], lo, hi)
            require(isinstance(logs, list), "incomplete registration response")
            if len(logs) >= 1000:
                raise ValueError("result limit might truncate the registration inventory")
        except ValueError as exc:
            limits = ("range", "limit", "response size", "too many", "more than")
            if lo == hi or not any(x in str(exc).lower() for x in limits):
                raise
            mid = (lo + hi) // 2
            window(lo, mid)
            window(mid + 1, hi)
            return
        for log in logs:
            require(not log.get("removed", False) and log["address"].lower() == proxy
                    and len(log["topics"]) == 2 and log["topics"][0].lower() == topic
                    and lo <= int(log["blockNumber"], 16) <= hi, "invalid Paymaster registration receipt")
            org = log["topics"][1].lower()
            require(re.fullmatch(r"0x[0-9a-f]{64}", org) and org not in ids, "invalid or duplicate registration")
            ids.add(org)
    for lo in range(baseline["blockNumber"]+1, pin["block"]+1, 1_000_000):
        window(lo, min(lo+999_999, pin["block"]))
    require(chain.block(pin["block"])[1] == pin["hash"].lower(), "registration scan header changed")
    return sorted(ids)


def backing_inputs(ctx, network):
    ctx.require_pin(network)
    ctx.require_plan()
    baseline_bytes = DEFAULT_BACKING.read_bytes()
    require(hashlib.sha256(baseline_bytes).hexdigest() == REVIEWED_BACKING_SHA256,
            "canonical Paymaster inventory differs from the independently reviewed historical snapshot")
    baseline = json.loads(baseline_bytes)[network]
    pin = ctx.pins[network]
    reviewed = baseline if pin["hash"].lower() == baseline["blockHash"].lower() else None
    if reviewed is None:
        raw = FORK_SNAPSHOTS.read_bytes()
        require(hashlib.sha256(raw).hexdigest() == REVIEWED_FORK_SHA256, "unreviewed bundled release snapshot")
        snapshot = json.loads(raw)[network]
        if pin["hash"].lower() == snapshot["blockHash"].lower():
            # The native Forge snapshot records the ledger and census at this block. Only the
            # immutable contract identity fields come from the original deployment inventory.
            reviewed = {k: (baseline[k] if k in ("proxy", "entryPoint", "creationBlock") else snapshot[k])
                        for k in baseline}
    source = os.getenv("PAYMASTER_BACKING_SNAPSHOTS")
    data = json.loads(Path(source).read_text())[network] if source else reviewed
    require(data is not None, f"Supply PAYMASTER_BACKING_SNAPSHOTS for the chosen {network} header")
    require(data["blockHash"].lower() == pin["hash"].lower() and data["blockNumber"] == pin["block"],
            f"Supply PAYMASTER_BACKING_SNAPSHOTS with an independent {network} reconciliation for the chosen header")
    chain_id = NETWORKS[network][0]
    require(data["chainId"] == chain_id and data["creationBlock"] == baseline["creationBlock"]
            and data["proxy"].lower() == baseline["proxy"].lower()
            and data["entryPoint"].lower() == baseline["entryPoint"].lower()
            and re.fullmatch(r"0x[0-9a-fA-F]{64}", data["reconciliation"])
            and type(data["shortfall"]) is int and data["shortfall"] >= 0, "invalid Paymaster snapshot identity")
    if reviewed is not None:
        require(data["orgIds"] == reviewed["orgIds"] and data["reconciliation"] == reviewed["reconciliation"]
                and data["shortfall"] == reviewed["shortfall"], "inventory differs from the reviewed pinned reconciliation")
    if pin["hash"].lower() != baseline["blockHash"].lower():
        require(pin["block"] > baseline["blockNumber"], "new snapshot must extend the reviewed registration history")
        primary = os.getenv(network.upper()+"_PAYMASTER_LOG_RPC") or ctx.log_rpc[network]
        secondary = os.getenv(network.upper()+"_PAYMASTER_INDEPENDENT_RPC") or ctx.independent_rpc[network]
        require(urlsplit(primary).hostname != urlsplit(secondary).hostname,
                "fresh Paymaster reconciliation requires two independently operated log providers")
        with ThreadPoolExecutor(max_workers=2) as pool:
            first, second = pool.map(lambda rpc: registered_since(rpc, pin, baseline, chain_id), [primary, secondary])
        require(first == second == data["orgIds"], "fresh registration inventory is incomplete or providers disagree")
    return data


def rehearse_backing(ctx, network, data, remediation):
    selector, result = ("rehearseFunding", "originalShortfall") if remediation else ("run", "shortfall")
    label = f"paymaster-{network}-{'remediation' if remediation else 'observation'}"
    args = ["--sig", selector+"(string,bytes32,bytes32[],bytes32)", str(ctx.plan), ctx.digest,
            "["+",".join(data["orgIds"])+"]", data["reconciliation"]]
    sim = ctx.forge(label, PAYMASTER, network, args=args)
    amount = re.search(r"^"+result+r": uint256 (\d+)\b", sim.stdout, re.MULTILINE)
    require(amount is not None and int(amount[1]) == data["shortfall"], "fork result differs from the reviewed backing")
    missing = data["shortfall"]
    unit = NETWORKS[network][1]
    display = f"{Decimal(missing).scaleb(-18):f} {unit}"
    if missing and remediation:
        return f"Fork signer deposited exactly {display} into EntryPoint; activation and ledger balances verified."
    if missing:
        count = len(data["orgIds"])
        noun = "organization" if count == 1 else "organizations"
        ctx.blocked(f"{display} shortfall across {count} registered {noun}. "
                    f"Unfunded activation reverted. Freeze traffic, reconcile current claims, then fund "
                    f"EntryPoint.depositTo({data['proxy']}) at {data['entryPoint']}.")
    return f"Activation passed with existing backing for {len(data['orgIds'])} registered organizations."


def run_financial(ctx):
    ctx.check("route-wrapper-staging", lambda: stage_wrappers(ctx))
    ctx.check("route-wrapper-migration", lambda: simulate_route(ctx))
    for network in NETWORKS:
        # Load independently reviewed inputs once per chain. A top-up test can fail even when the
        # untouched fork has already established the blocker, so record them as separate decisions.
        data = {}
        def load():
            if not data:
                data.update(backing_inputs(ctx, network))
            return data
        ctx.check(f"paymaster-{network}-backing", lambda: rehearse_backing(ctx, network, load(), False))
        ctx.check(f"paymaster-{network}-funding", lambda: rehearse_backing(ctx, network, load(), True))
    ctx.check("route-queue-and-preparation", lambda: check_queue(ctx))
