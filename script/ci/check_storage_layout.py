#!/usr/bin/env python3
"""Compare clean Forge builds made with --build-info --ast --extra-output storageLayout."""

import argparse
from collections import defaultdict
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess


# Proxy and beacon implementation contracts. Keep this inventory in sync with deployments.
TARGETS = {
    (f"src/{name}.sol", name)
    for name in (
        "AuthorityRouter", "DirectDemocracyVoting", "EducationHub", "EligibilityModule",
        "Executor", "HybridVoting", "ImplementationRegistry", "MembershipAuthority",
        "OrgDeployer", "OrgRegistry", "ParticipationToken", "PasskeyAccount",
        "PasskeyAccountFactory", "PaymasterHub", "PaymentManager", "QuickJoin",
        "TaskManager", "ToggleModule", "UniversalAccountRegistry", "ZkEmailInvites",
    )
} | {("src/cashout/CashOutRelay.sol", "CashOutRelay")}

# Retiring an accessor requires an explicitly reviewed replacement contract and function.
# The comparison still requires a compatible root reachable from the same implementation.
RETIRED = {
    ("src/libs/PaymasterSponsorshipLib.sol", "PaymasterSponsorshipLib", name):
        ("src/PaymasterHub.sol", "PaymasterHub", name)
    for name in ("_getOrgsStorage", "_getFinancialsStorage", "_getGracePeriodStorage")
}

# Content pins for accesses whose storage encoding cannot be inferred from their syntax.
BEACON_SLOT = 0xA3F0AD74E5423AEBFD80D3EF4346578335A9A72AEAEE59FF6CB3582B35133D50
CHECKPOINT_ACCESS = ("lib/openzeppelin-contracts/contracts/utils/structs/Checkpoints.sol", "Checkpoints", "_unsafeAccess")
TOKEN_WRITER = ("src/ParticipationToken.sol", "ParticipationToken", "_writeERC20String")
DELEGATE_HELPER = ("lib/openzeppelin-contracts/contracts/utils/Address.sol", "Address", "functionDelegateCall")
REVIEWED = {
    CHECKPOINT_ACCESS: {
        "fa0409e593ccef11cbbefb7ed3b83eb2911250ebb31bdb23701feb4c8c02ec15",
        "497b3c5ce604df99235222ac112dd24e1ad6dda3d0fb68b8b338b2db0a0818b0",
        "c4f193a2fb7d121ac0fb3d1e0a366a765869f4fb8a610d80daba55c30a4ff8b8",
    },
    TOKEN_WRITER: {"da38443b6d4e10c5f105e680f1ca54aa144aba7fc7173dea25b41c6637f0430c"},
    # The OZ upgrade initializer delegates to the new implementation. Its dynamic
    # target must be approved by the release workflow that runs this comparison.
    DELEGATE_HELPER: {"d075a83c46c9af9d131cf8b3d0faefa5612b8c7aa99604bb59cc124c537e7963"},
}

WORD = 2**256


def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)


def load_build(directory, targets=TARGETS):
    files = sorted(Path(directory).glob("*.json"))
    if len(files) != 1:
        raise ValueError(f"{directory}: expected one clean Solidity build, found {len(files)}")
    build = json.loads(files[0].read_text())
    for path, name in sorted(targets):
        compiled = build["output"]["contracts"].get(path, {}).get(name)
        if compiled is not None and "storageLayout" not in compiled:
            artifact = files[0].parent.parent / Path(path).name / f"{name}.json"
            payload = json.loads(artifact.read_text())
            if payload["ast"] != build["output"]["sources"][path]["ast"]:
                raise ValueError(f"{artifact}: storage layout artifact AST differs from build-info")
            compiled["storageLayout"] = payload["storageLayout"]
    return build


def compiler(version):
    locations = (
        os.getenv("STORAGE_LAYOUT_SOLC"),
        Path.home() / ".svm" / version / f"solc-{version}",
        Path.home() / ".local" / "share" / "svm" / version / f"solc-{version}",
        Path.home() / "Library" / "Application Support" / "svm" / version / f"solc-{version}",
        shutil.which("solc"),
    )
    for path in locations:
        if path and Path(path).is_file():
            return str(path)
    raise ValueError(f"local solc {version} unavailable; set STORAGE_LAYOUT_SOLC")


@lru_cache(maxsize=None)
def keccak(data):
    try:
        return int.from_bytes(hashlib.new("KECCAK-256", data).digest(), "big")
    except ValueError:
        pass  # Older OpenSSL versions do not expose Ethereum Keccak.
    return int(subprocess.check_output(
        ["cast", "keccak", "0x" + data.hex()], text=True,
        env=dict(os.environ, FOUNDRY_DISABLE_NIGHTLY_WARNING="1"),
    ), 16)


def compile_fixtures(build, requests):
    if not requests:
        return {}
    solc = compiler(build["solcVersion"])
    version = subprocess.check_output([solc, "--version"], text=True).rsplit("Version: ", 1)[-1].strip()
    expected = build["solcLongVersion"].lstrip("v")
    if version != expected and not version.startswith((expected + "+", expected + ".")):
        raise ValueError(f"compiler version mismatch: expected {expected}, found {version}")
    sources = {path: {"content": data["content"]} for path, data in build["input"]["sources"].items()}
    selections = {"*": {"": ["ast"]}}
    names = {path: f"PoaStorageLayoutFixture{i}" for i, path in enumerate(requests)}
    for path, expressions in requests.items():
        name = names[path]
        fields = "\n".join(f"{typ} private fixture{i};" for i, (typ, _) in enumerate(expressions))
        sources[path]["content"] += f"\ncontract {name} {{\n{fields}\n}}\n"
        selections[path] = {name: ["storageLayout"]}
    settings = dict(build["input"]["settings"], outputSelection=selections)
    result = subprocess.run(
        [solc, "--standard-json", "--no-import-callback"], check=True, text=True,
        input=json.dumps({"language": "Solidity", "sources": sources, "settings": settings}),
        stdout=subprocess.PIPE,
    )
    output = json.loads(result.stdout)
    errors = [entry["formattedMessage"] for entry in output.get("errors", []) if entry["severity"] == "error"]
    if errors:
        raise ValueError("compiler storage fixtures failed:\n" + "\n".join(errors))
    ids, paths = ast_index(output)
    fixtures = {}
    for path, expressions in requests.items():
        layout = output["contracts"][path][names[path]]["storageLayout"]
        for expression, field in zip(expressions, layout["storage"], strict=True):
            actual = type_references(ids[field["astId"]]["typeName"], ids, paths)
            if actual != expression[1]:
                raise ValueError(f"{path}: storage fixture resolved a different declaration for {expression[0]}")
            fixtures[path, expression] = encoding(layout, field["type"], ids)
    return fixtures


def ast_index(output):
    ids, paths = {}, {}
    for path, source in output["sources"].items():
        for node in walk(source["ast"]):
            if "nodeType" in node and "id" in node:
                ids[node["id"]] = node
                paths[node["id"]] = path
    return ids, paths


def type_references(type_node, ids, paths):
    refs = [node["referencedDeclaration"] for node in walk(type_node) if node.get("nodeType") == "UserDefinedTypeName"]
    return tuple((paths[ref], ids[ref]["canonicalName"]) for ref in refs)


def encoding(layout, type_id, ids, active=()):
    if type_id in active:
        raise ValueError(f"recursive compiler storage type needs explicit coverage: {type_id}")
    info = layout["types"][type_id]
    active = (*active, type_id)
    size = int(info["numberOfBytes"])
    kind = info["encoding"]
    if "members" in info:
        return ("struct", size, tuple(
            (member["label"], int(member["slot"]), member["offset"], encoding(layout, member["type"], ids, active))
            for member in info["members"]
        ))
    if kind == "mapping":
        return (kind, size, encoding(layout, info["key"], ids, active), encoding(layout, info["value"], ids, active))
    if "base" in info:
        # The base encoding determines packing and stride. The compiler label preserves
        # the declared fixed length even when different lengths occupy the same bytes.
        length = re.search(r"\[(\d*)\]$", info["label"])[1]
        return ("array", kind, size, length, encoding(layout, info["base"], ids, active))
    declared = re.fullmatch(r"t_(enum|userDefinedValueType)\(.+\)(\d+)", type_id)
    if declared:
        definition = ids[int(declared[2])]
        if declared[1] == "enum":
            return ("enum", kind, size, tuple(member["name"] for member in definition["members"]))
        underlying = definition["underlyingType"]["typeDescriptions"]["typeString"]
        return ("value type", kind, size, info["label"], underlying)
    return ("scalar", kind, size, info["label"])


def compatible(old, new, append=False):
    if old[0] != new[0]:
        return False
    if old[0] == "struct":
        return (
            (new[1] >= old[1] if append else new[1] == old[1])
            and (len(new[2]) >= len(old[2]) if append else len(new[2]) == len(old[2]))
            and all(a[:3] == b[:3] and compatible(a[3], b[3]) for a, b in zip(old[2], new[2]))
        )
    if old[0] == "enum":
        return old[:3] == new[:3] and new[3][:len(old[3])] == old[3]
    if old[0] == "mapping":
        return old[:3] == new[:3] and compatible(old[3], new[3], append=True)
    return old == new


class Layouts:
    def __init__(self, build, targets=TARGETS, retired=RETIRED):
        self.build = build
        self.retired = retired
        self.ids, self.paths = ast_index(build["output"])
        self.owners = {}
        self.libraries = set()
        self.functions = {}
        self.initializers = {}
        self.reassigned = set()
        self.contracts = {}
        self.accessors = defaultdict(list)
        self.roots = defaultdict(list)
        self.aliases = {}
        self.manual_slots = {}
        self.extractions = {}
        contracts = {}
        output = build["output"]
        for path, source in sorted(output["sources"].items()):
            for node in walk(source["ast"]):
                if node.get("nodeType") == "InlineAssembly":
                    refs = {r["src"]: r["declaration"] for r in node["externalReferences"]}
                    self.reassigned.update(
                        refs[lhs["src"]] for stmt in walk(node["AST"])
                        if stmt.get("nodeType") == "YulAssignment"
                        for lhs in stmt["variableNames"] if lhs["src"] in refs
                    )
                if node.get("nodeType") == "UnaryOperation" and node["operator"] in ("++", "--", "delete"):
                    self.reassigned.add(node["subExpression"].get("referencedDeclaration"))
                if node.get("nodeType") == "Assignment":
                    self.reassigned.update(
                        item.get("referencedDeclaration") for item in walk(node["leftHandSide"])
                        if item.get("nodeType") == "Identifier"
                    )
                if node.get("nodeType") == "VariableDeclarationStatement" and len(node["declarations"]) == 1:
                    decl = node["declarations"][0]
                    if decl:
                        self.initializers[decl["id"]] = node.get("initialValue")
            for contract in source["ast"]["nodes"]:
                if contract["nodeType"] == "FunctionDefinition":
                    self.functions[contract["id"]] = (path, "", contract)
                if contract["nodeType"] != "ContractDefinition":
                    continue
                key = (path, contract["name"])
                contracts[key] = contract
                if contract["contractKind"] == "library":
                    self.libraries.add(key)
                for node in contract["nodes"]:
                    self.owners[node["id"]] = key
                    if node["nodeType"] in ("FunctionDefinition", "ModifierDefinition"):
                        self.functions[node["id"]] = (*key, node)
        requests = defaultdict(dict)
        pending = []
        token_members = []
        derived = []
        for target in sorted(targets):
            if target not in contracts:
                raise ValueError(f"upgrade target missing from build: {target}")
            layout = output["contracts"][target[0]][target[1]]["storageLayout"]
            self.contracts[target] = [
                (field["label"], int(field["slot"]), field["offset"], encoding(layout, field["type"], self.ids))
                for field in layout["storage"]
            ]
            parents = [self.ids[i] for i in contracts[target]["linearizedBaseContracts"]]
            for parent in parents:
                for decl in parent["nodes"]:
                    if decl.get("constant") and decl["name"].endswith(("_SLOT", "_OFFSET", "_LOCATION")):
                        self.manual_slots[target, parent["name"], decl["name"]] = self.expression(decl["value"])
            for function_id in self.storage_functions(target, parents):
                path, owner, fun = self.functions[function_id]
                if function_id not in self.extractions:
                    self.extractions[function_id] = list(self.extract(path, owner, fun))
                for node in walk(fun.get("body")):
                    if node.get("nodeType") != "FunctionCall":
                        continue
                    writer_id = node["expression"].get("referencedDeclaration")
                    writer = self.functions.get(writer_id)
                    if writer and (*writer[:2], writer[2]["name"]) == TOKEN_WRITER:
                        token_members.append((target, self.signature(path, owner, fun), self.expression(node["arguments"][0])))
                for slot, type_path, typ in self.extractions[function_id]:
                    requests[type_path][typ] = None
                    item = (target, self.signature(path, owner, fun), slot, type_path, typ)
                    (derived if slot is None else pending).append(item)
        fixtures = compile_fixtures(build, requests)
        for target, signature, slot, path, typ in pending:
            shape = fixtures[path, typ]
            self.accessors[target, signature].append((slot, shape))
            if not isinstance(slot, int) or not 0 <= slot < WORD:
                raise ValueError(f"invalid storage slot in {signature}")
            self.roots[target, slot].append(shape)
        for target, signature, _, path, typ in derived:
            self.verify_checkpoint_array(target, signature, fixtures[path, typ])
        for target, signature, offset in token_members:
            self.record_token_string(target, signature, offset)

    def verify_checkpoint_array(self, target, signature, array):
        if array[:4] != ("array", "dynamic_array", 32, "") or array[4][:2] != ("struct", 32):
            raise ValueError(f"{signature}: compiler checkpoint array does not have a one-slot stride")
        roots = [field[3] for field in self.contracts[target]]
        roots.extend(shape for (consumer, _), shapes in self.roots.items() if consumer == target for shape in shapes)
        while roots:
            shape = roots.pop()
            if shape == array:
                return
            roots.extend(element for element in shape if isinstance(element, tuple))
        raise ValueError(f"{signature}: no matching checkpoint array in compiler storage for {target}")

    def record_token_string(self, target, signature, offset):
        # The reviewed assembly implements Solidity's short and long string encoding.
        # Bind each call to the actual compiler field in the inherited OZ ERC20 root.
        slot = self.manual_slots[target, "ParticipationToken", "ERC20_STORAGE_SLOT"]
        label = {
            self.manual_slots[target, "ParticipationToken", "ERC20_NAME_OFFSET"]: "_name",
            self.manual_slots[target, "ParticipationToken", "ERC20_SYMBOL_OFFSET"]: "_symbol",
        }.get(offset)
        fields = [
            typ for root in self.roots.get((target, slot), ()) if root[0] == "struct"
            for name, member_slot, byte_offset, typ in root[2]
            if name == label and member_slot == offset and byte_offset == 0
            and typ == ("scalar", "bytes", 32, "string")
        ]
        if len(fields) != 1 or signature[2] != {"_name": "setName", "_symbol": "setSymbol"}.get(label):
            raise ValueError(f"{signature}: ERC20 string write disagrees with compiler storage layout")
        self.aliases[target, slot + offset] = slot
        self.roots[target, slot + offset].append(fields[0])
        self.accessors[target, signature].append((slot + offset, fields[0]))

    @staticmethod
    def signature(path, owner, fun):
        params = tuple(p["typeDescriptions"]["typeString"] for p in fun["parameters"]["parameters"])
        return (path, owner, fun["name"] or fun.get("kind"), params)

    def storage_functions(self, target, parents):
        functions = self.reachable(parents)
        consumed = {self.functions[ref][:2] for ref in functions}
        # Some historical mirrors are already unused by their library. Compare
        # them as well when the named implementation consumes that library.
        # Replacement proof still uses the implementation's reachable accessors.
        historical = [
            ref for ref, (path, owner, fun) in self.functions.items()
            if (path, owner) in consumed and (path, owner) in self.libraries
            and fun["nodeType"] == "FunctionDefinition" and not fun["parameters"]["parameters"]
            and self.retired.get((path, owner, fun["name"]), ())[:2] == target
        ]
        return sorted(set(functions) | set(historical))

    def reachable(self, parents):
        # Public entry points and modifiers lead to internal functions and statically
        # named library functions, including using-for calls. Resolve virtual overrides
        # conservatively across the implementation's linearization.
        overrides = defaultdict(list)
        same_context = {self.owners[node["id"]] for parent in parents for node in parent["nodes"]}
        queue = []
        for parent in parents:
            for node in parent["nodes"]:
                if node["nodeType"] != "FunctionDefinition":
                    continue
                for base in node.get("baseFunctions", []):
                    overrides[base].append(node["id"])
                if node.get("visibility") in ("public", "external") or node.get("kind") in ("receive", "fallback"):
                    queue.append(node["id"])
        seen = set()
        while queue:
            ref = queue.pop()
            if ref in seen or ref not in self.functions:
                continue
            path, owner, fun = self.functions[ref]
            key = (path, owner)
            if owner and key not in same_context and key not in self.libraries:
                continue
            seen.add(ref)
            queue.extend(overrides[ref])
            for node in walk([fun.get("body"), fun.get("modifiers")]):
                if node.get("nodeType") in ("Identifier", "MemberAccess", "IdentifierPath"):
                    queue.append(node.get("referencedDeclaration"))
        return sorted(seen)

    def expression(self, node, active=()):
        if node is None:
            raise ValueError("storage slot has no resolvable initializer")
        kind = node["nodeType"]
        ref = node.get("referencedDeclaration")
        if ref in self.ids and ref not in active:
            decl = self.ids[ref]
            if decl.get("constant"):
                return self.expression(decl["value"], (*active, ref))
            if ref in self.initializers and ref not in self.reassigned:
                return self.expression(self.initializers[ref], (*active, ref))
        if kind == "Literal":
            if node["kind"] in ("string", "hexString", "unicodeString"):
                return bytes.fromhex(node["hexValue"])
            if node["kind"] == "number" and not node.get("subdenomination"):
                return int(node["value"], 16 if node["value"].startswith("0x") else 10)
        if kind == "UnaryOperation" and node["operator"] == "~":
            return (WORD - 1) ^ self.expression(node["subExpression"], active)
        if kind == "BinaryOperation":
            left = self.expression(node["leftExpression"], active)
            right = self.expression(node["rightExpression"], active)
            op = node["operator"]
            if op == "+" and left + right < WORD:
                return left + right
            if op == "-" and left >= right:
                return left - right
            if op == "&":
                return left & right
        if kind == "FunctionCall":
            callee = node["expression"]
            args = node["arguments"]
            if len(args) == 1:
                value = self.expression(args[0], active)
                if node.get("kind") == "typeConversion":
                    name = callee.get("typeName", {}).get("name")
                    if name in ("bytes32", "uint256", "uint", "uint8") and isinstance(value, int):
                        if name == "uint8" and not 0 <= value < 256:
                            raise ValueError("narrowing conversion in storage slot")
                        return value
                if (callee.get("name") == "keccak256" and callee.get("referencedDeclaration", 0) < 0
                        and isinstance(value, bytes)):
                    return keccak(value)
                if (callee.get("memberName") == "encode"
                        and callee["expression"].get("typeDescriptions", {}).get("typeIdentifier") == "t_magic_abi"):
                    if isinstance(value, int) and args[0]["typeDescriptions"]["typeString"] in ("uint256", "bytes32"):
                        return value.to_bytes(32, "big")
        raise ValueError(f"unsupported storage slot expression at {node.get('src')} ({kind})")

    def yul_slot(self, node, refs):
        if node["src"] in refs:
            decl = self.ids[refs[node["src"]]]
            if decl.get("constant"):
                return self.expression(decl["value"])
            if decl["id"] not in self.reassigned:
                return self.expression(self.initializers.get(decl["id"]))
        if node["nodeType"] == "YulLiteral" and node["kind"] == "number":
            return int(node["value"], 0)
        raise ValueError("unresolved Yul slot")

    def fixture_type(self, var):
        node = var["typeName"]
        typ = re.sub(r"\b(?:struct|enum|contract) ", "", node["typeDescriptions"]["typeString"])
        return typ, type_references(node, self.ids, self.paths)

    def extract(self, path, owner, fun):
        key = (path, owner, fun["name"])
        if owner == "StorageSlot":
            return
        if key == CHECKPOINT_ACCESS:
            yield None, path, self.checkpoint_array(fun)
            return
        body = list(walk(fun.get("body")))
        direct = {node["expression"]["id"] for node in body if node.get("nodeType") == "FunctionCall"}
        for node in body:
            provider = self.owners.get(node.get("referencedDeclaration"))
            if provider and provider[1] == "StorageSlot" and node.get("referencedDeclaration") in self.functions:
                if node["id"] not in direct:
                    raise ValueError(f"{key}: indirect StorageSlot access requires review")
            if node.get("nodeType") == "FunctionCall":
                call = node["expression"]
                ref = call.get("referencedDeclaration")
                provider = self.owners.get(ref)
                if provider and provider[1] == "StorageSlot":
                    if len(node["arguments"]) != 1 or self.ids[ref]["parameters"]["parameters"][0]["typeDescriptions"]["typeString"] != "bytes32":
                        raise ValueError(f"{key}: unsupported StorageSlot overload")
                    result = self.storage_slot_helper(self.ids[ref])
                    yield self.expression(node["arguments"][0]), provider[0], self.fixture_type(result)
                if call.get("memberName") == "delegatecall":
                    self.require_review(key, fun)
            if node.get("nodeType") != "InlineAssembly":
                continue
            refs = {r["src"]: r["declaration"] for r in node["externalReferences"]}
            covered = set()
            for stmt in walk(node["AST"]):
                if stmt.get("nodeType") == "YulAssignment":
                    beacon_read = self.beacon_read(stmt, refs)
                    if beacon_read:
                        covered.add(stmt["value"]["src"])
                        yield BEACON_SLOT, path, ("address", ())
                    for lhs in stmt["variableNames"]:
                        if lhs["name"].endswith(".slot"):
                            if len(stmt["variableNames"]) != 1 or lhs["src"] not in refs:
                                raise ValueError(f"{key}: unsupported slot assignment")
                            var = self.ids[refs[lhs["src"]]]
                            try:
                                slot = self.yul_slot(stmt["value"], refs)
                            except ValueError as exc:
                                raise ValueError(f"{key}: {exc} at {stmt['src']}") from exc
                            yield slot, path, self.fixture_type(var)
                if stmt.get("nodeType") != "YulFunctionCall":
                    continue
                op = stmt["functionName"]["name"]
                if stmt["src"] in covered:
                    continue
                if op in ("sload", "sstore", "tload", "tstore", "delegatecall", "callcode", "verbatim") or op.startswith("verbatim_"):
                    self.require_review(key, fun)

    def beacon_read(self, assignment, refs):
        # ERC-1967 defines the beacon slot as an address. Recognize direct reads
        # into an address variable and leave other raw operations for review.
        rhs = assignment["value"]
        lhs = assignment["variableNames"]
        if rhs["nodeType"] != "YulFunctionCall" or rhs["functionName"]["name"] != "sload" or len(lhs) != 1:
            return False
        decl = self.ids.get(refs.get(lhs[0]["src"]), {})
        if decl.get("typeDescriptions", {}).get("typeString") != "address":
            return False
        try:
            return self.yul_slot(rhs["arguments"][0], refs) == BEACON_SLOT
        except ValueError:
            return False

    def checkpoint_array(self, fun):
        # The upstream helper computes keccak256(array.slot) + index. Keep the
        # complete reviewed body pinned and independently check its element stride.
        self.require_review(CHECKPOINT_ACCESS, fun)
        array, _ = fun["parameters"]["parameters"]
        return self.fixture_type(array)

    @staticmethod
    def storage_slot_helper(fun):
        parameter, = fun["parameters"]["parameters"]
        result, = fun["returnParameters"]["parameters"]
        statements = fun["body"]["statements"]
        if len(statements) == 1 and statements[0]["nodeType"] == "InlineAssembly":
            assembly = statements[0]
            refs = {r["src"]: r["declaration"] for r in assembly["externalReferences"]}
            statements = assembly["AST"]["statements"]
            if len(statements) == 1 and statements[0]["nodeType"] == "YulAssignment":
                assignment = statements[0]
                lhs = assignment["variableNames"]
                if (len(lhs) == 1 and lhs[0]["name"].endswith(".slot")
                        and refs.get(lhs[0]["src"]) == result["id"]
                        and refs.get(assignment["value"]["src"]) == parameter["id"]):
                    return result
        raise ValueError("unsupported StorageSlot accessor implementation")

    def require_review(self, key, fun):
        start, length, _ = map(int, fun["src"].split(":"))
        source = self.build["input"]["sources"][key[0]]["content"].encode()
        digest = hashlib.sha256(source[start:start + length]).hexdigest()
        if digest not in REVIEWED.get(key, ()):
            raise ValueError(f"{key}: unsupported storage access requires review ({digest})")


def storage_words(shape, offset=0):
    size = shape[1] if shape[0] in ("struct", "mapping") else shape[2]
    return (offset + size + 31) // 32


def root_issues(layout, label):
    issues = []
    by_target = defaultdict(list)
    for (target, slot), shapes in layout.roots.items():
        if any(shape != shapes[0] for shape in shapes[1:]):
            issues.append(f"{label} storage mirrors differ for {target} at {slot:#066x}")
        end = slot + max(map(storage_words, shapes))
        if end > WORD:
            issues.append(f"{label} storage root wraps for {target} at {slot:#066x}")
        by_target[target].append((slot, end))
    for target, roots in by_target.items():
        ordinary = [(slot, slot + storage_words(shape, offset)) for _, slot, offset, shape in layout.contracts[target]]
        preceding = []
        for slot, end in sorted(roots):
            alias = layout.aliases.get((target, slot))
            if any(base < end and slot < stop for base, stop in ordinary):
                issues.append(f"{label} manual root overlaps ordinary storage for {target} at {slot:#066x}")
            if any(slot < stop and base != alias for base, stop in preceding):
                issues.append(f"{label} manual roots overlap for {target} at {slot:#066x}")
            preceding.append((slot, end))
    return issues


def compare(old, new, retired=RETIRED):
    issues = []
    for key, slot in old.manual_slots.items():
        if new.manual_slots.get(key) != slot:
            issues.append(f"manual slot or field offset changed in {key}")
    for key, fields in old.contracts.items():
        current = new.contracts.get(key)
        if current is None or len(current) < len(fields) or any(
            a[:3] != b[:3] or not compatible(a[3], b[3]) for a, b in zip(fields, current)
        ):
            issues.append(f"ordinary storage changed in {key}")
    issues.extend(root_issues(old, "baseline"))
    issues.extend(root_issues(new, "candidate"))
    for (target, signature), roots in old.accessors.items():
        key = (target, signature)
        current = new.accessors.get(key)
        if current is None and signature[3] == () and signature[:3] in retired:
            replacement = retired[signature[:3]]
            current = [
                root for (consumer, accessor), entries in new.accessors.items()
                if consumer == target and accessor == (*replacement, ())
                for root in entries
            ]
        remaining = list(current or ())
        for slot, shape in roots:
            for i, (candidate, new_shape) in enumerate(remaining):
                if slot == candidate and compatible(shape, new_shape, append=True):
                    remaining.pop(i)
                    break
            else:
                issues.append(f"missing or incompatible storage access {key} at {slot:#066x}")
    return issues


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline")
    parser.add_argument("candidate")
    args = parser.parse_args()
    try:
        old = Layouts(load_build(args.baseline))
        new = Layouts(load_build(args.candidate))
        if not old.contracts or not old.accessors:
            raise ValueError("empty reference layout")
        errors = compare(old, new)
        if errors:
            raise ValueError("\n".join(errors))
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
        raise SystemExit(str(exc)) from exc
    print(f"Compared {len(old.contracts)} proxy implementations and {sum(map(len, old.accessors.values()))} storage accesses.")
