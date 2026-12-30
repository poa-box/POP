#!/usr/bin/env python3
"""Rebuild the exceptional Wave G historical runtimes and compare every byte at pinned blocks.

Run from the repository root. Source revisions name reproducible builds, not unique deployment provenance.
"""
import argparse
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


MAIN = "fa37b3e7341c9225bdc1ab6a9ba94ee41a876c8d"
ELIGIBILITY_RELEASE = "820dd76b135af3fdee2ca49bd26146d0821c0212"
SEED = "src/libs/MembershipAuthoritySeed.sol"
ACCOUNT = "src/UniversalAccountRegistry.sol"
ELIGIBILITY = "src/EligibilityModule.sol"
CASHOUT = "src/cashout/CashOutRelay.sol"
HEADERS = {
    "arbitrum": (42161, 527215385, "0x4b33f71b573920614056d35d002de47cec7b2f57ccb05d9185b003b134a9ffbd"),
    "gnosis": (100, 49450110, "0x37462b56de0e581bbc0bda4751de81afad6d57dd2f3afb8a42dad6a2fd63c7de"),
    "base": (8453, 61798041, "0x3272f3445a03522794a5e142eb07ff8ad21c5d729261cf67c8058f3ece66e099"),
}


def check(condition, error):
    if not condition:
        raise ValueError(error)


def command(*argv, **kwargs):
    return subprocess.check_output(argv, **kwargs).decode().strip()


def build(solc, revision, runs, sources, remappings):
    with tempfile.TemporaryDirectory() as tmp:
        tree = Path(tmp)
        # Use committed sources rather than the candidate's edited working tree.
        with tarfile.open(fileobj=io.BytesIO(subprocess.check_output(["git", "archive", revision, "src"]))) as archive:
            archive.extractall(tree, filter="data")
        (tree / "lib").symlink_to(Path("lib").resolve(), target_is_directory=True)
        for line in command("git", "ls-tree", revision, "lib/").splitlines():
            mode, _, commit, path = line.split()
            if mode == "160000":
                check(command("git", "-C", path, "rev-parse", "HEAD") == commit, f"wrong dependency revision for {path}")
        settings = {
            "optimizer": {"enabled": True, "runs": runs}, "viaIR": True, "evmVersion": "cancun",
            "metadata": {"bytecodeHash": "none"}, "remappings": remappings,
            "outputSelection": {p: {Path(p).stem: ["evm.deployedBytecode"]} for p in sources},
        }
        request = {"language": "Solidity", "sources": {p: {"urls": [p]} for p in sources}, "settings": settings}
        output = json.loads(command(solc, "--base-path", tmp, "--allow-paths", str(Path("lib").resolve()),
                                    "--standard-json", cwd=tree, input=json.dumps(request).encode()))
        errors = [m["formattedMessage"] for m in output.get("errors", []) if m["severity"] == "error"]
        check(not errors, "\n".join(errors))
        return {p: output["contracts"][p][Path(p).stem]["evm"]["deployedBytecode"] for p in sources}


def runtime(bytecode, address, source):
    check(not bytecode.get("linkReferences"), "unexpected linked dependency")
    data = bytearray.fromhex(bytecode["object"])
    fixed = bytecode.get("immutableReferences", {})
    if source in (SEED, CASHOUT):
        # Solc's library call guard and OZ UUPSUpgradeable.__self both encode the deployed address.
        check(len(fixed) == 1, f"unexpected self-address references for {source}")
        if source == SEED:
            check("library_deploy_address" in fixed, "unexpected library guard")
        value = int(address, 16).to_bytes(32, "big")
        for ref in next(iter(fixed.values())):
            i = ref["start"]
            check(ref["length"] == 32 and i + 32 <= len(data) and data[i:i + 32] == bytes(32), "invalid immutable")
            data[i:i + 32] = value
    else:
        check(not fixed, "unexpected immutables")
    return "0x" + data.hex()


def verify(args):
    solc = str(Path(args.solc).resolve())
    check("0.8.33+commit.64118f21" in command(solc, "--version"), "use Solidity 0.8.33+commit.64118f21")
    remaps = json.loads(command("forge", "config", "--json"))["remappings"]
    env = dict(os.environ, FOUNDRY_DISABLE_NIGHTLY_WARNING="1")
    chain_id, block, block_hash = HEADERS[args.chain]
    def cast(*parts):
        return command("cast", *parts, "--rpc-url", args.rpc or args.chain, env=env)
    def check_header():
        check(int(cast("chain-id")) == chain_id and json.loads(cast("block", str(block), "--json"))["hash"] == block_hash,
              "chain or pinned block mismatch")
    check_header()
    targets = (
        [(CASHOUT, "0x495d73811fbc4072a3ab46a2c271c1556501bea4", MAIN, 200, [ELIGIBILITY, ACCOUNT, CASHOUT])]
        if args.chain == "base" else [
            (ELIGIBILITY, "0xB138504a06d1eD636EA2C485a7F055Ce79f9D37E", ELIGIBILITY_RELEASE, 200, [ELIGIBILITY, ACCOUNT]),
            (SEED, "0xbe64af72adfab7fbd0677262ce0087b4cf420dc8", MAIN, 200, [SEED, ACCOUNT]),
            (ACCOUNT, "0x71b6D7CD3872bba8BbeBC3e278F40d5B15F8CC07", MAIN,
             100 if args.chain == "arbitrum" else 200, [SEED, ACCOUNT]),
        ]
    )
    cache = {}
    for source, address, revision, runs, sources in targets:
        key = revision, runs, tuple(sources)
        if key not in cache:
            cache[key] = build(solc, revision, runs, sources, remaps)
        expected = runtime(cache[key][source], address, source)
        check(cast("code", address, "--block", str(block)).lower() == expected, f"runtime mismatch for {source}")
        print(args.chain, block, source, address, command("cast", "keccak", expected, env=env), revision, runs)
    check_header()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("chain", choices=HEADERS)
    parser.add_argument("--solc", required=True, help="path to the pinned native compiler")
    parser.add_argument("--rpc", help="archive RPC URL or Foundry alias")
    try:
        verify(parser.parse_args())
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
