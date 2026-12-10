#!/usr/bin/env python3
"""Build a dependency-ordered CREATE3 staging plan from one clean production build."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
from verify_upgrade_release import bytecode_for, keccak, load_compilation, materialize, require

DEPLOYER = "4ac8b5ebeb9d8c3de3180ddf381d552d59e8835a"
# Solady CREATE3.PROXY_INITCODE_HASH. The Forge script independently checks every address with the installed DD.
PROXY_INIT_HASH = "21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f"

BEACONS = {
    "Executor", "HybridVoting", "DirectDemocracyVoting", "MembershipAuthority", "TaskManager",
    "OrgDeployer", "OrgRegistry", "ParticipationToken", "EducationHub", "PaymentManager",
    "PaymasterHub", "AuthorityRouter", "UniversalAccountRegistry", "PasskeyAccount",
}
STANDALONE = {
    "GovernanceFactory": "src/factories/GovernanceFactory.sol",
    "PasskeyAccountRecoveryFallback": "src/PasskeyAccountRecoveryFallback.sol",
}


def predict(name, version):
    salt = keccak(b"POA_IMPL".hex() + keccak(name.encode().hex())[2:] + keccak(version.encode().hex())[2:])[2:]
    proxy = keccak("ff" + DEPLOYER + salt + PROXY_INIT_HASH)[-40:]
    return "0x" + keccak("d694" + proxy + "01")[-40:]


def self_immutable_ids(build):
    result = set()
    for src in build["output"]["sources"].values():
        for contract in src["ast"]["nodes"]:
            for node in contract.get("nodes", []):
                if node.get("mutability") != "immutable":
                    continue
                value = node.get("value") or {}
                args = value.get("arguments", [])
                if (value.get("kind") == "typeConversion" and value.get("typeDescriptions", {}).get("typeString") == "address"
                        and len(args) == 1 and args[0].get("nodeType") == "Identifier" and args[0].get("name") == "this"):
                    result.add(str(node["id"]))
    return result


def make_plan(build, targets, library_version):
    settings = build["input"]["settings"]
    require(build["solcVersion"] == "0.8.33" and settings["viaIR"] and settings["evmVersion"] == "cancun" and
            settings["optimizer"]["enabled"] and settings["optimizer"]["runs"] == 200 and
            settings["metadata"]["bytecodeHash"] == "none" and not settings.get("libraries"),
            "expected a clean, unlinked Poa production build")
    self_ids = self_immutable_ids(build)
    entries = {}
    addresses = {}

    def add(source, name, version, is_beacon):
        qualified = source + ":" + name
        if qualified in entries:
            require(entries[qualified]["version"] == version, "conflicting versions for " + qualified)
            return entries[qualified]["predicted"]
        contract = build["output"]["contracts"][source][name]
        require(not any(a.get("inputs") for a in contract["abi"] if a["type"] == "constructor"),
                "constructor arguments need a separate deployment: " + qualified)
        init = contract["evm"]["bytecode"]
        runtime = bytecode_for(build, qualified)
        libs = {}
        for bytecode in [init, runtime]:
            for path, names in bytecode.get("linkReferences", {}).items():
                for lib_name in names:
                    lib_fqn = path + ":" + lib_name
                    if lib_fqn not in libs:
                        libs[lib_fqn] = {"address": add(path, lib_name, library_version, False)}

        def bound(bytecode, immutables):
            links = {path + ":" + lib for path, names in bytecode.get("linkReferences", {}).items() for lib in names}
            return materialize(bytecode, {key: libs[key] for key in links}, immutables)

        predicted = predict(name, version)
        require(predicted not in addresses, "deterministic address collision for " + qualified)
        addresses[predicted] = qualified
        immutables = {}
        for key, refs in runtime.get("immutableReferences", {}).items():
            require(key in self_ids or key == "library_deploy_address", "unrecognized immutable on " + qualified)
            require(len({r["length"] for r in refs}) == 1, "inconsistent immutable reference widths")
            immutables[key] = "0x" + predicted[2:].rjust(2 * refs[0]["length"], "0")
        code = bound(runtime, immutables)
        require(0 < len(code) <= 24576 * 2, "invalid runtime length for " + qualified)
        entries[qualified] = dict(creationCode="0x" + bound(init, {}), isRegisteredType=is_beacon,
                                  name=name, predicted=predicted, runtimeHash=keccak(code), version=version)
        return predicted

    for value in targets:
        name, sep, version = value.partition("=")
        require(sep and re.fullmatch(r"[a-zA-Z0-9._-]+", version), "expected a NAME=VERSION candidate")
        require(name in BEACONS or name in STANDALONE, "unsupported audit component: " + name)
        add(STANDALONE.get(name, "src/" + name + ".sol"), name, version, name in BEACONS)
    return {"entries": list(entries.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path, help="production output directory with exactly one build-info JSON")
    parser.add_argument("--candidate", action="append", required=True, metavar="NAME=VERSION")
    parser.add_argument("--library-version", required=True, help="common release-specific CREATE3 salt label for linked libraries")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    require(re.fullmatch(r"[a-zA-Z0-9._-]+", args.library_version), "invalid library version")
    plan = make_plan(load_compilation(args.build), args.candidate, args.library_version)
    data = (json.dumps(plan, indent=2) + "\n").encode()
    args.output.write_bytes(data)
    print("Plan SHA-256", "0x" + hashlib.sha256(data).hexdigest())
    for row in plan["entries"]:
        print(row["name"], row["version"], row["predicted"], row["runtimeHash"])


if __name__ == "__main__":
    main()
