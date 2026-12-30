"""Fork checks for the reviewed CREATE3 package, organization governance, wallets and treasuries."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import re
from pathlib import Path
from urllib.parse import urlsplit

from verify_legacy_route_queue import Chain


WALLET_EVENT = "0xf5493120d2d01cb5b6c36e95466192409ff774fd8dab4f1c653dde8072078244"
# Sorted 20-byte account addresses from the independently matched factory receipts in WALLET-BEACON.md.
WALLETS = {
    "arbitrum": dict(factory="0xbd3de10fd95f398e8a02c98c4026d6f5661cdbe5", start=440000000,
                     block=527215385, digest="f2a4b876ff8bd3a52c417caa20446aa8dd71fcada0b7fcfc1f2c59248ca64f32",
                     span=2500000),
    "gnosis": dict(factory="0x6b5e116688a0903a80d9eb9e0cbbdbd3ad3ce025", start=44000000,
                   block=49450110, digest="4de15aeb531e05fb3be6a4841154465bd03d64da190c9376df815bff57c50922",
                   span=250000),
}
ASSETS = {
    ("arbitrum", "0xaf88d065e77c8cc2239327c5edb3a432268e5831"): (6, "USDC"),
    ("gnosis", "0xa555d5344f6fb6c65da19e403cb4c1ec4a1a5ee3"): (18, "BREAD"),
}
PREFIX = "script/upgrades/"


def number(output, name, type_name=""):
    suffix = f": {type_name}" if type_name else ""
    matches = re.findall(r"^\s*" + re.escape(name + suffix) + r" (\d+)(?: \[[^\n]*\])?\s*$", output, re.M)
    if len(matches) != 1:
        raise ValueError(f"Missing or repeated {name} in fork result")
    return int(matches[0])


def money(chain, asset, amount):
    units = ASSETS.get((chain, asset.lower()))
    if units is None:
        return f"{amount} base units of {asset}"
    decimals, symbol = units
    # Format integer base units exactly, including assets whose amounts exceed decimal precision.
    whole, fraction = divmod(amount, 10**decimals)
    amount_text = f"{whole}.{fraction:0{decimals}d}".rstrip("0").rstrip(".")
    return f"{amount_text} {symbol}"


def complete_logs(reader, address, topics, lo, hi):
    """Read one inclusive interval, splitting when the archive enforces a range or result cap."""
    try:
        logs = reader.logs(address, topics, lo, hi)
    except ValueError as exc:
        if lo == hi or not any(message in str(exc).lower() for message in (
            "block range", "block span", "too many", "result limit", "response size", "query returned more",
        )):
            raise
    else:
        if not isinstance(logs, list):
            raise ValueError("Invalid archive log response")
        if len(logs) < 1000:
            if any(not lo <= int(log["blockNumber"], 16) <= hi for log in logs):
                raise ValueError("Archive returned logs outside the requested interval")
            return logs
        if lo == hi:
            raise ValueError("Single block log response may be truncated")
    mid = (lo + hi) // 2
    return complete_logs(reader, address, topics, lo, mid) + complete_logs(reader, address, topics, mid + 1, hi)


def wallet_logs(url, spec, start, end):
    reader = Chain(url)
    def interval(bounds):
        lo, hi = bounds
        logs = complete_logs(reader, spec["factory"], [WALLET_EVENT], lo, hi)
        rows = []
        for log in logs:
            topics = log["topics"]
            block = int(log["blockNumber"], 16)
            if (log["address"].lower() != spec["factory"] or log.get("removed") or not lo <= block <= hi
                    or len(topics) != 3 or topics[0].lower() != WALLET_EVENT
                    or not re.fullmatch(r"0x0{24}[0-9a-f]{40}", topics[1].lower())):
                raise ValueError("Invalid factory AccountCreated event")
            rows.append((block, log["blockHash"], log["transactionHash"], int(log["logIndex"], 16),
                         "0x" + topics[1][-40:].lower()))
        return rows
    span = spec["span"]
    windows = [(lo, min(lo + span - 1, end)) for lo in range(start, end + 1, span)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        return sorted(row for group in pool.map(interval, windows) for row in group)


def wallet_inventory(ctx, chain):
    ctx.require_pin(chain)
    spec = WALLETS[chain]
    pin = ctx.pins[chain]
    height = pin["block"]
    if height < spec["block"]:
        raise ValueError("Wallet census precedes the independently verified checkpoint")
    state = Chain(ctx.rpc[chain])
    primary = ctx.log_rpc[chain]
    if Chain(primary).block(height)[1].lower() != pin["hash"].lower():
        raise ValueError("Wallet log archive disagrees with the selected block")
    if state.rpc("eth_getCode", spec["factory"], hex(spec["start"] - 1)) != "0x":
        raise ValueError("Wallet log scan starts after factory deployment")
    rows = wallet_logs(primary, spec, spec["start"], height)
    historical = sorted(account for block, *_, account in rows if block <= spec["block"])
    actual = hashlib.sha256(b"".join(bytes.fromhex(account[2:]) for account in historical)).hexdigest()
    if actual != spec["digest"]:
        raise ValueError("Factory accounts differ from the independently verified historical receipt set")
    if height > spec["block"]:
        # A distinct archive covers new registrations after the independently reviewed prefix.
        other = os.getenv(f"{chain.upper()}_WALLET_AUDIT_RPC") or ctx.independent_rpc[chain]
        if (urlsplit(other).hostname == urlsplit(primary).hostname
                or Chain(other).block(height)[1].lower() != pin["hash"].lower()):
            raise ValueError("An independent archive agreeing on the block is required for new factory receipts")
        if wallet_logs(other, spec, spec["block"] + 1, height) != [r for r in rows if r[0] > spec["block"]]:
            raise ValueError("Independent archives disagree on new factory registrations")
    accounts = sorted(row[-1] for row in rows)
    if len(set(accounts)) != len(accounts):
        raise ValueError("Repeated creation address in the factory inventory")
    (ctx.out / f"{chain}-factory-accounts.json").write_text(json.dumps({
        "factory": spec["factory"], "block": height, "blockHash": pin["hash"], "accounts": accounts,
        "registrationTransactions": [row[2] for row in rows],
    }, indent=2) + "\n")
    return accounts


def simulation(ctx, label, target, chain, signature=None, values=()):
    ctx.require_pin(chain)
    if signature:
        ctx.require_plan()
    args = ["--sig", signature, ctx.plan, ctx.digest, *values] if signature else []
    proc = ctx.forge(label, PREFIX + target, chain, args=args, timeout=900)
    if "Script ran successfully." not in proc.stdout:
        raise ValueError("Missing successful Forge simulation confirmation")
    return proc.stdout


def stage(ctx, chain):
    label = chain + "-candidate-staging"
    result = simulation(ctx, label + "-runtimes", "StageSecurityCandidates.s.sol:SimSecurityCandidateStaging",
                        chain, "run(string,bytes32)")
    planned = len(json.loads(Path(ctx.plan).read_text())["entries"])
    if not re.search(r"^\s*\d+: uint256 " + str(planned) + r"\s*$", result, re.M):
        raise ValueError("Fork did not verify the expected candidate count")
    simulation(ctx, label + "-transactions", "StageSecurityCandidates.s.sol:StageSecurityCandidates",
               chain, "run(string,bytes32)")
    return f"{planned} candidate runtimes verified; the transaction-producing staging script ran in dry-run mode."


def executor(ctx, chain):
    result = simulation(ctx, chain + "-executor", "UpgradeProtocolExecutor.s.sol:SimExecutorUpgrade", chain)
    count = number(result, "Registered organizations inspected")
    followers = number(result, "Executor proxies following upgraded root")
    return f"{followers} following Executor proxies upgraded and checked across {count} registered organizations."


def factory(ctx, chain):
    result = simulation(ctx, chain + "-factory", "RehearseGovernanceFactory.s.sol:RehearseGovernanceFactory",
                        chain, "run(string,bytes32)")
    return f"Factory pointer switched through the installed controller; {number(result, 'Existing organizations')} existing organizations checked."



def registry_modules(ctx, chain, verified):
    result = simulation(ctx, chain + "-registry-and-modules",
                        "RehearseRegistryAndModules.s.sol:RehearseRegistryAndModules", chain, "run(string,bytes32)")
    proxies = number(result, "educationProxies", "uint256")
    rebound = number(result, "reboundDomains", "uint256")
    switched = re.findall(r"^knownReadersSwitched: bool (true|false)$", result, re.M)
    if len(switched) != 1 or proxies == 0:
        raise ValueError("Missing physical proxy or router readback")
    verified[chain] = (rebound, switched[0] == "true")
    return (f"OrgRegistry v4, AuthorityRouter v2 and EducationHub v6 root switches passed. "
            f"Checked the physical registry and {proxies} education proxies, their module records and authority pointers.")


def router_bindings(ctx, chain):
    """Reconstruct active domains through the pin and check their current address and org domain."""
    factory_spec = WALLETS[chain]
    source, state = Chain(ctx.log_rpc[chain]), Chain(ctx.rpc[chain])
    router = "0x9591d1e139dcfbe0ba12d6477b85d1035a2417f1"
    bound = "0x477ee12bef2f2c114d0dbdd2650ad48d16958e21a9e8956cef5102af4b6185e1"
    unbound = "0x9410c2d1f468e6b456d362767f095f3e3c9aba591ec86bfcac4185222fb33663"
    height = ctx.pins[chain]["block"]
    start, span = factory_spec["start"], factory_spec["span"]
    if (state.rpc("eth_getCode", router, hex(start - 1)) != "0x"
            or source.block(height)[1] != ctx.pins[chain]["hash"].lower()):
        raise ValueError("Archive does not cover the router from before deployment to the selected fork")
    def scan(lo):
        hi = min(lo + span - 1, height)
        # Some archives limit multi-topic OR queries to 100,000 blocks.
        events = []
        for topic in (bound, unbound):
            events.extend(complete_logs(source, router, [topic], lo, hi))
        rows = []
        for e in events:
            t = e["topics"]
            block = int(e["blockNumber"], 16)
            if (e.get("removed") or e["address"].lower() != router or len(t) != 4 or t[0] not in (bound, unbound)
                    or not lo <= block <= hi or not re.fullmatch(r"0x0{24}[0-9a-f]{40}", t[3].lower())):
                raise ValueError("Invalid router binding event")
            rows.append((block, int(e["logIndex"], 16), t[0], t[1], int(t[2], 16), "0x" + t[3][-40:].lower()))
        return rows
    with ThreadPoolExecutor(max_workers=2) as pool:
        rows = sorted(r for group in pool.map(scan, range(start, height + 1, span)) for r in group)
    active = {}
    seen = set()
    for block, index, event, org, domain, authority in rows:
        if (block, index) in seen or not 0 < domain < 2**32 or int(authority,16) == 0:
            raise ValueError("Invalid router log position, domain or authority")
        seen.add((block, index))
        if event == bound and domain not in active:
            active[domain] = (org, authority)
        elif event == unbound and active.get(domain) == (org, authority):
            del active[domain]
        else:
            raise ValueError("Inconsistent historical bind/unbind sequence")
    orgs = {"arbitrum": "0x7b023b9566b96616d54935ae8de80579c93f62ac",
            "gnosis": "0x3744b372abc41589226313f2bb1db3acaa22a854"}
    matched = True
    for domain, (org, authority) in active.items():
        address_word = state.call(router, "0x30317458" + format(domain << 224, "064x"), height)
        if int(address_word, 16) != int(authority, 16):
            raise ValueError("Current router state disagrees with the historical binding")
        matched &= int(state.call(orgs[chain], "0x7f9d69e8" + org[2:], height), 16) >> 224 == domain
    (ctx.out / f"{chain}-active-router-bindings.json").write_text(json.dumps(
        dict(block=height, blockHash=ctx.pins[chain]["hash"], events=len(rows), active=active), indent=2) + "\n")
    return len(active), matched


def router_cutover(ctx, chain, verified):
    if chain not in verified:
        raise ValueError("Registered roots and physical router migration evidence are incomplete")
    rebound, switched = verified[chain]
    total, matched = router_bindings(ctx, chain)
    if not matched or (switched and total != rebound):
        ctx.blocked(f"The fork restored {rebound} registered domain bindings but {total} remain active in the historical router. "
                    "Reconcile every historical domain with its current organization before moving readers.")
    detail = (f"On the fork, {rebound} existing domain bindings were recreated by their organization Executors and "
              "the authorized local controller moved the OrgRegistry and PaymasterHub readers to a replacement"
              if switched else f"The fork could reproduce {rebound} domain bindings before a registered governance path failed")
    ctx.blocked("The direct ERC1967 router still selects v1 after the root upgrade and rejects its admin's in-place upgrade. "
                + detail + ". Reconcile the complete binding history and any other consumers, authorize a replacement "
                "and its bindings, then verify each reader before retiring the old address.")


def ballot(ctx):
    result = simulation(ctx, "arbitrum-existing-ballot", "SimArbitrumExecutorBallot.s.sol:SimArbitrumExecutorBallot",
                        "arbitrum")
    return f"Existing Hybrid governor proposal {number(result, 'Hybrid proposal finalized with checked token name change')} executed the checked token rename."


def fresh(ctx):
    result = simulation(ctx, "arbitrum-fresh-organization", "SimArbitrumFreshOrganization.s.sol:SimArbitrumFreshOrganization",
                        "arbitrum", "runFresh(string,bytes32)")
    seats = number(result, "Fresh organization members")
    if "New-governor ballot passed, existing shared implementations restored" not in result:
        raise ValueError("Missing final fresh governance consistency check")
    return f"OrgRegistry v4 static genesis with {seats} seats and binding ballot passed after restoring the shared roots."


def wallets(ctx, chain, verified):
    ctx.require_pin(chain)
    ctx.require_plan()
    accounts = wallet_inventory(ctx, chain)
    result = simulation(ctx, chain + "-wallets", "RehearseWalletBeacon.s.sol:RehearseWalletBeacon", chain,
                        "run(string,bytes32,address[])", ["[" + ",".join(accounts) + "]"])
    if number(result, "walletsChecked", "uint256") != len(accounts):
        raise ValueError("Wallet fork did not check the complete factory census")
    missing = number(result, "Wallets without an active credential")
    quorum = number(result, "Wallets with a configured guardian quorum")
    primary = number(result, "adoptedEpoch", "uint256")
    fallback = number(result, "fallbackEpoch", "uint256")
    if not 0 < primary < fallback or not 0 <= missing <= len(accounts) or not 0 <= quorum <= len(accounts):
        raise ValueError("Invalid wallet epoch or credential census")
    verified[chain] = (len(accounts), missing, quorum)
    return f"{len(accounts)} factory wallets followed the original beacon through epochs {primary} and {fallback}; {quorum} have configured guardian recovery."


def treasury(ctx, chain, verified):
    result = simulation(ctx, chain + "-treasury", "RehearseTreasuryUpgrade.s.sol:RehearseTreasuryUpgrade", chain,
                        "runAll(string,bytes32)")
    tasks = number(result, "TaskManager")
    distributions = number(result, "PaymentManager")
    orgs = number(result, "Organizations inspected")
    projects = []
    deficits = []
    excluded = []
    for entry in result.splitlines():
        fields = entry.strip().split()
        if fields[:3] == ["Excluded", "static", "treasury"]:
            if (len(fields) != 9 or fields[3] not in ("TaskManager", "PaymentManager")
                    or any(not re.fullmatch(r"0x[0-9a-fA-F]{40}", a) for a in fields[4:7])
                    or any(not n.isdecimal() for n in fields[7:])):
                raise ValueError("Malformed treasury pin result")
            _, _, _, module, proxy, beacon, implementation, native, bread = fields
            excluded.append(dict(module=module, proxy=proxy, beacon=beacon, implementation=implementation,
                                 nativeBalanceWei=int(native), breadBalanceWei=int(bread)))
        if fields[:2] == ["Project", "allocation"]:
            if len(fields) != 8 or fields[7] not in ("modeled", "pending"):
                raise ValueError("Malformed treasury allocation result")
            _, _, proxy, project, token, amount, deficit, state = fields
            projects.append(dict(proxy=proxy, project=int(project), asset=token, amount=int(amount),
                                 assetShortfall=int(deficit), governorExecutionModeled=state == "modeled"))
        if fields[:2] == ["Distribution", "deficit"]:
            if len(fields) != 5:
                raise ValueError("Malformed distribution deficit result")
            _, _, proxy, token, amount = fields
            deficits.append(dict(proxy=proxy, asset=token, amount=int(amount)))
    project_keys = {(p["proxy"].lower(), p["project"], p["asset"].lower()) for p in projects}
    deficit_keys = {(d["proxy"].lower(), d["asset"].lower()) for d in deficits}
    if (len(project_keys) != len(projects) or len(deficit_keys) != len(deficits)
            or len(projects) != number(result, "projectCommitments", "uint256")
            or len(deficits) != number(result, "distributionDeficits", "uint256")
            or len(projects) != result.count("Project reserve awaiting governance allocation")
            or len(deficits) != result.count("Distribution backing shortfall")):
        raise ValueError("Duplicate or missing structured treasury results")
    task_proxies = number(result, "TaskManager migrated proxies")
    payment_proxies = number(result, "PaymentManager migrated proxies")
    if (len(excluded) != number(result, "staticExceptions", "uint256")
            or len(excluded) != number(result, "Static treasury exceptions")
            or len({e["proxy"].lower() for e in excluded}) != len(excluded)
            or task_proxies + sum(e["module"] == "TaskManager" for e in excluded) > orgs
            or payment_proxies + sum(e["module"] == "PaymentManager" for e in excluded) > orgs):
        raise ValueError("Incomplete treasury census or duplicate static pin")
    report = dict(organizations=orgs, tasks=tasks, distributions=distributions, projects=projects,
                  distributionDeficits=deficits, migratedTaskProxies=task_proxies,
                  migratedPaymentProxies=payment_proxies, excludedStaticTreasuries=excluded)
    (ctx.out / f"{chain}-treasury.json").write_text(json.dumps(report, indent=2) + "\n")
    verified[chain] = report
    return (f"{orgs} organizations inspected. Reconciled {tasks} tasks on {task_proxies} migrated TaskManager proxies "
            f"and {distributions} distributions on {payment_proxies} migrated PaymentManager proxies. "
            f"{len(excluded)} separately pinned treasuries retained their original implementation and observed balances.")


def treasury_pin_readiness(ctx, chain, verified):
    if chain not in verified:
        raise ValueError("Treasury pin inventory is incomplete")
    excluded = verified[chain]["excludedStaticTreasuries"]
    if excluded:
        modules = ", ".join(e["module"] for e in excluded)
        ctx.blocked(f"Decentral Park has independent treasury pins ({modules}). "
                    "The shared upgrade preserved each pin. Investigate the treasuries' asset movements, establish "
                    "the implementation's approved provenance and reconcile outstanding obligations with the organization. "
                    "See gnosis-treasury.json for the proxy, beacon, implementation and observed balances.")
    return "No separately pinned treasury was found in the checked treasury inventory."


def treasury_readiness(ctx, chain, verified):
    if chain not in verified:
        raise ValueError("Treasury migration evidence is incomplete")
    report = verified[chain]
    totals, funding = {}, {}
    for project in report["projects"]:
        key = project["asset"].lower()
        totals[key] = totals.get(key, 0) + project["amount"]
        # The per-asset balance is shared by projects on the same proxy.
        funding[(project["proxy"], key)] = project["assetShortfall"]
    actions = []
    if totals:
        amounts = ", ".join(money(chain, asset, value) for asset, value in totals.items())
        modeled = sum(row["governorExecutionModeled"] for row in report["projects"])
        actions.append(f"Vote to confirm budgets and allocate {amounts} across {len(report['projects'])} projects. "
                       f"{modeled} allocation calls passed through the configured governor/Executor path on the fork")
    for (proxy, asset), amount in funding.items():
        if amount:
            actions.append(f"Fund {proxy} with {money(chain, asset, amount)} to cover bounty commitments")
    for row in report["distributionDeficits"]:
        actions.append(f"Back outstanding distributions on {row['proxy']} with {money(chain, row['asset'], row['amount'])}")
    if actions:
        ctx.blocked(". ".join(actions) + ". See the per-project treasury JSON.")
    return "The treasury proxies that followed the shared upgrade have no outstanding project allocation or distribution backing shortfall."


def wallet_access(ctx, chain, verified):
    if chain not in verified:
        raise ValueError("Wallet migration evidence is incomplete")
    count, missing, quorum = verified[chain]
    if missing:
        ctx.blocked(f"{missing} factory wallets lack an active credential. Resolve access with the holders before migration.")
    return (f"All {count} wallet accounts have an active credential on-chain; {quorum} have a configured guardian quorum. "
            "Confirm credential possession with holders before live activation.")


def run_rehearsals(ctx):
    verified_treasuries, verified_wallets, verified_routers = {}, {}, {}
    for chain in ("arbitrum", "gnosis"):
        ctx.check(chain + "-candidate-staging", lambda chain=chain: stage(ctx, chain))
        ctx.check(chain + "-executor", lambda chain=chain: executor(ctx, chain))
        ctx.check(chain + "-factory", lambda chain=chain: factory(ctx, chain))
        ctx.check(chain + "-registry-and-modules", lambda chain=chain: registry_modules(ctx, chain, verified_routers))
        ctx.check(chain + "-router-singleton-cutover", lambda chain=chain: router_cutover(ctx, chain, verified_routers))
        if chain == "arbitrum":
            ctx.check("arbitrum-existing-ballot", lambda: ballot(ctx))
            ctx.check("arbitrum-fresh-organization", lambda: fresh(ctx))
        ctx.check(chain + "-wallets", lambda chain=chain: wallets(ctx, chain, verified_wallets))
        ctx.check(chain + "-wallet-access", lambda chain=chain: wallet_access(ctx, chain, verified_wallets))
        ctx.check(chain + "-treasury", lambda chain=chain: treasury(ctx, chain, verified_treasuries))
        if chain == "gnosis":
            ctx.check("gnosis-treasury-static-pin", lambda: treasury_pin_readiness(ctx, "gnosis", verified_treasuries))
        ctx.check(chain + "-treasury-allocations", lambda chain=chain: treasury_readiness(ctx, chain, verified_treasuries))
