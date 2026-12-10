#!/usr/bin/env python3
"""Read-only preparation and confirmation of a local PaymasterHub migration."""
import argparse
import json
import subprocess
import sys
import urllib.request
from pathlib import Path


def cast(*args):
    return subprocess.check_output(["cast", *args], text=True).strip()


def hash_words(*values):
    return cast("keccak", "0x" + "".join(f"{int(value, 16) if isinstance(value, str) else value:064x}"
                                       for value in values))


def event(signature):
    return cast("keccak", signature)


def rpc(url, method, *params):
    data = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(url, data, {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response:
        result = json.load(response)
    if "error" in result:
        raise ValueError(f"{method}: {result['error']}")
    return result["result"]


def block_hash(url, block):
    return rpc(url, "eth_getBlockByNumber", hex(block), False)["hash"]


def require_finalized(url, block):
    finalized = rpc(url, "eth_getBlockByNumber", "finalized", False)
    if not finalized or block > int(finalized["number"], 16):
        raise ValueError("pinned block is not finalized")


def words(raw):
    return [int(raw[i:i + 64], 16) for i in range(2, len(raw), 64)]


def address(raw):
    return f"0x{int(raw, 16) & ((1 << 160) - 1):040x}"


def call(url, target, block, signature, *params):
    return rpc(url, "eth_call", {"to": target, "data": cast("calldata", signature, *params)}, hex(block))


def logs(url, proxy, topics, start, end, chunk):
    for lo in range(start, end + 1, chunk):
        yield from rpc(url, "eth_getLogs", {
            "address": proxy, "topics": topics, "fromBlock": hex(lo), "toBlock": hex(min(lo + chunk - 1, end)),
        })


def identity(url, args, block):
    proxy = args.proxy
    if int(rpc(url, "eth_chainId"), 16) != args.chain:
        raise ValueError("unexpected chain ID")
    manager = address(call(url, proxy, block, "POA_MANAGER()"))
    if manager != args.manager:
        raise ValueError("unexpected PaymasterHub local manager")
    beacon = address(rpc(url, "eth_getStorageAt", proxy,
                         "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50", hex(block)))
    if beacon != args.beacon:
        raise ValueError("unexpected PaymasterHub beacon")
    beacon_manager = address(call(url, beacon, block, "owner()"))
    if args.manager_kind == "direct":
        if args.controller != manager or beacon_manager != manager:
            raise ValueError("direct manager must own the beacon and be the proxy's configured manager")
    else:
        core = address(call(url, args.controller, block, "poaManager()"))
        if core != beacon_manager or address(call(url, core, block, "owner()")) != args.controller:
            raise ValueError("controller does not own the local beacon manager")
        if manager != core:
            raise ValueError("proxy manager does not match the sender of the controller's adminCall")
    registered_beacon = address(call(url, beacon_manager, block, "getBeaconById(bytes32)", event("PaymasterHub")))
    if registered_beacon != beacon:
        raise ValueError("unexpected beacon registration for PaymasterHub")
    ep = address(call(url, proxy, block, "ENTRY_POINT()"))
    runtime = rpc(url, "eth_getCode", ep, hex(block))
    if cast("keccak", runtime) != "0x8db5ff695839d655407cc8490bb7a5d82337a86a6b39c3f0258aa6c3b582fc58":
        raise ValueError("unexpected EntryPoint v0.7 runtime")
    owner = address(call(url, args.controller, block, "owner()"))
    return ep, owner


def inventory(url, args, chunk):
    require_finalized(url, args.block)
    if block_hash(url, args.block) != args.block_hash:
        raise ValueError("snapshot block hash mismatch")
    ep, owner = identity(url, args, args.block)
    if args.from_block == 0 or rpc(url, "eth_getCode", args.proxy, hex(args.from_block - 1)) != "0x":
        raise ValueError("from-block must be the proxy creation block")
    if rpc(url, "eth_getCode", args.proxy, hex(args.from_block)) == "0x":
        raise ValueError("proxy missing at the declared creation block")
    registrations = {}
    for log in logs(url, args.proxy, [event("OrgRegistered(bytes32,uint256,uint256)")],
                    args.from_block, args.block, chunk):
        org = log["topics"][1]
        if org in registrations or log.get("removed", False):
            raise ValueError("duplicate or removed registration log")
        registrations[org] = {
            "block_hash": log["blockHash"],
            "transaction_hash": log["transactionHash"],
            "log_index": int(log["logIndex"], 16),
            "data": log["data"],
        }
    org_ids = sorted(registrations)
    solidarity = words(call(url, args.proxy, args.block, "getSolidarityFund()"))[0]
    deposit = words(call(url, ep, args.block, "balanceOf(address)", args.proxy))[0]
    digest = hash_words(args.chain, args.proxy, ep, solidarity)
    rows = []
    claims = 0
    for org in org_ids:
        if words(call(url, args.proxy, args.block, "getOrgConfig(bytes32)", org))[0] == 0:
            raise ValueError(f"unregistered org {org}")
        deposited, spent, *_ = words(call(url, args.proxy, args.block, "getOrgFinancials(bytes32)", org))
        rows.append({"id": org, "deposited": deposited, "spent": spent, "registration": registrations[org]})
        claims += max(deposited - spent, 0)
        digest = hash_words(digest, org, deposited, spent)
    runtime = rpc(url, "eth_getCode", args.implementation, hex(args.block))
    if runtime == "0x" or cast("keccak", runtime) != args.implementation_hash:
        raise ValueError("implementation must be deployed and match the reviewed runtime hash at the snapshot")
    if block_hash(url, args.block) != args.block_hash:
        raise ValueError("snapshot changed during reconciliation")
    activation = cast("calldata", "initializeLiquidity(bytes32[],bytes32)", f"[{','.join(org_ids)}]", digest)
    upgrade = {"satellite": "upgradeBeaconDirect", "hub": "upgradeBeaconLocal", "direct": "upgradeBeacon"}[args.manager_kind]
    return {
        "chain": args.chain, "proxy": args.proxy, "manager": args.manager, "controller": args.controller, "controller_owner": owner,
        "beacon": args.beacon, "entry_point": ep, "from_block": args.from_block,
        "block": args.block, "block_hash": args.block_hash, "implementation": args.implementation,
        "implementation_hash": args.implementation_hash, "version": args.version, "manager_kind": args.manager_kind,
        "orgs": rows, "org_claims": claims, "solidarity": solidarity, "entry_point_deposit": deposit,
        "snapshot_shortfall": max(claims + solidarity - deposit, 0), "reconciliation": digest,
        "upgrade": {"to": args.controller, "data": cast("calldata", f"{upgrade}(string,address,string)",
                                                    "PaymasterHub", args.implementation, args.version)},
        "activate": {"to": args.controller, "data": cast("calldata", "adminCall(address,bytes)", args.proxy, activation)},
    }


def verify(url, args, manifest, chunk):
    block = args.verify_block
    require_finalized(url, block)
    if block <= args.block or block_hash(url, block) != args.verify_hash:
        raise ValueError("verification block must follow the snapshot and match the pinned hash")
    ep, _ = identity(url, args, block)
    if ep != manifest["entry_point"]:
        raise ValueError("EntryPoint changed")
    impl = address(call(url, args.beacon, block, "implementation()"))
    if impl != args.implementation or cast("keccak", rpc(url, "eth_getCode", impl, hex(block))) != args.implementation_hash:
        raise ValueError("reviewed implementation is not active")
    if next(logs(url, args.proxy, [event("OrgRegistered(bytes32,uint256,uint256)")],
                 args.block + 1, block, chunk), None):
        raise ValueError("registration inventory changed after the snapshot")
    activations = list(logs(url, args.proxy, [event("LegacyLiquidityReconciled(bytes32)"), manifest["reconciliation"]],
                            args.block + 1, block, chunk))
    if len(activations) != 1:
        raise ValueError("missing unique activation of the reviewed reconciliation")
    active, claims, solidarity, deposit = words(call(url, args.proxy, block, "getLiquidity()"))
    if active != 1 or claims != manifest["org_claims"] or solidarity != manifest["solidarity"] or deposit < claims + solidarity:
        raise ValueError("activation or backing mismatch; verify before resuming traffic")
    if block_hash(url, block) != args.verify_hash:
        raise ValueError("verification block changed")
    return {"chain": args.chain, "proxy": args.proxy, "block": block, "block_hash": args.verify_hash,
            "activation_tx": activations[0]["transactionHash"], "claims": claims, "solidarity": solidarity,
            "entry_point_deposit": deposit}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("mode", choices=["prepare", "verify"])
    for name in ("rpc", "independent-rpc", "block-hash", "version", "implementation-hash"):
        cli.add_argument("--" + name, required=True)
    for name in ("proxy", "manager", "controller", "beacon", "implementation"):
        cli.add_argument("--" + name, required=True, type=address)
    for name in ("chain", "from-block", "block"):
        cli.add_argument("--" + name, required=True, type=int)
    cli.add_argument("--manager-kind", required=True, choices=["hub", "satellite", "direct"])
    cli.add_argument("--chunk", type=int, default=10_000)
    cli.add_argument("--independent-chunk", type=int, default=2_000)
    cli.add_argument("--manifest", type=Path)
    cli.add_argument("--verify-block", type=int)
    cli.add_argument("--verify-hash")
    args = cli.parse_args()
    if args.rpc == args.independent_rpc or min(args.chunk, args.independent_chunk) < 1 or not 0 < args.from_block <= args.block:
        cli.error("use two independent archives and a valid inclusive block range")
    primary = inventory(args.rpc, args, args.chunk)
    if primary != inventory(args.independent_rpc, args, args.independent_chunk):
        raise ValueError("independent reconciliation mismatch")
    if args.mode == "verify":
        if not args.manifest or args.verify_block is None or not args.verify_hash:
            cli.error("verify requires --manifest, --verify-block and --verify-hash")
        if json.loads(args.manifest.read_text()) != primary:
            raise ValueError("reviewed manifest does not match independently reproduced snapshot")
        result = verify(args.rpc, args, primary, args.chunk)
        if result != verify(args.independent_rpc, args, primary, args.independent_chunk):
            raise ValueError("independent activation verification mismatch")
        primary = result
    print(json.dumps(primary, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
