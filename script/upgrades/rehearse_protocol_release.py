#!/usr/bin/env python3
"""Run the Poa release rehearsals and activation gates on disposable forks."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from time import monotonic
from urllib.parse import urlsplit

sys.dont_write_bytecode = True
from prepare_candidate_staging import load_compilation, make_plan
from verify_legacy_route_queue import Chain


ROOT = Path(__file__).resolve().parents[2]
CONFIG = ROOT / "script/config"
NETWORKS = {"arbitrum": 42161, "gnosis": 100, "base": 8453}
AUDITED = {
    "arbitrum": {"block": 532173849, "hash": "0x9d74fa27e7ef1891fd79410dee905ae28553e228a443f32b566c407cda5ee99b"},
    "gnosis": {"block": 49723754, "hash": "0xb8c6f2da51adb40ffdc007db0c31aa6b600b03cda914483cecbb7e5f2b55716d"},
    "base": {"block": 68754341, "hash": "0x0524695d914fbd3bd76593e3f05ff056d168a59ac5ca44880be67d1f5e58f5d1"},
}
DEFAULT_RPC = {
    "arbitrum": "https://arbitrum.gateway.tenderly.co",
    "gnosis": "https://gnosis.gateway.tenderly.co",
    "base": "https://mainnet.base.org",
}
DEFAULT_LOG_RPC = {"arbitrum": "https://arb1.arbitrum.io/rpc", "gnosis": "https://rpc.gnosis.gateway.fm"}
VERSIONS = (
    "Executor=v7", "HybridVoting=v15", "DirectDemocracyVoting=v15", "MembershipAuthority=v2",
    "TaskManager=v10", "OrgDeployer=v22", "OrgRegistry=v4", "ParticipationToken=v10", "EducationHub=v6",
    "PaymentManager=v5", "PaymasterHub=v21", "AuthorityRouter=v2", "UniversalAccountRegistry=v5",
    "PasskeyAccount=v4", "GovernanceFactory=protocol-security-1", "PasskeyAccountRecoveryFallback=protocol-security-1",
)
PLAN_DIGEST = "0xbdc3f361b864761994f0fbd04d27d8e925d247b6db34f39faebbd47b05c3541a"


class Blocked(Exception):
    """An established release condition was not met at the pinned state."""


class ReleaseRun:
    def __init__(self, pins, rpc, log_rpc, out, scratch):
        self.pins = pins
        self.rpc = rpc
        self.log_rpc = log_rpc
        self.logs_rpc = log_rpc["arbitrum"]
        self.independent_rpc = {chain: os.getenv(chain.upper() + "_INDEPENDENT_RPC") or DEFAULT_RPC[chain]
                                for chain in NETWORKS}
        self.out = out
        self.scratch = scratch
        self.plan = str((scratch / "plan.json").relative_to(ROOT))
        self.digest = PLAN_DIGEST
        self._checked_chains = set()
        self._plan_ok = False
        self._rows = {}
        self._current_logs = []
        self.started = datetime.now(timezone.utc).isoformat()

    def blocked(self, reason):
        raise Blocked(reason)

    def require_pin(self, chain):
        if chain not in self._checked_chains:
            raise ValueError(f"{chain} snapshot has not been verified")

    def require_plan(self):
        if not self._plan_ok:
            raise ValueError("The production candidate package has not been verified")

    def _redact(self, message):
        # Archive providers often carry credentials in paths or query parameters.
        return re.sub(r'https?://[^\s"\x27<>]+', "<RPC URL>", message)

    def command(self, label, argv, *, env=None, allowed=(0,), timeout=480):
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", label):
            raise ValueError("Invalid command log label")
        cmd = [str(a) for a in argv]
        if any(a == "--broadcast" or a.startswith("--broadcast=") or a == "--resume" for a in cmd):
            raise ValueError("Submission flags are invalid for a fork rehearsal")
        environment = {key: val for key, val in os.environ.items() if not key.startswith("FOUNDRY_")}
        environment.update({
            "FOUNDRY_PROFILE": "production", "FOUNDRY_FFI": "false", "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1",
            "FOUNDRY_BROADCAST": str(self.out / "forge-dry-runs"), "PYTHONDONTWRITEBYTECODE": "1",
            "EXECUTOR_VERSION": "v7",
        })
        if env:
            environment.update({str(k): str(v) for k, v in env.items()})
        # Give repeated operations separate evidence, including retries after a provider failure.
        path = self.out / f"{label}.log"
        suffix = 1
        while path.exists():
            suffix += 1
            path = self.out / f"{label}-{suffix}.log"
        self._current_logs.append(path.name)
        try:
            completed = subprocess.run(cmd, cwd=ROOT, env=environment, text=True, errors="replace",
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            partial = exc.stdout or b""
            partial = partial.decode(errors="replace") if isinstance(partial, bytes) else partial
            path.write_text(self._redact(partial) + f"\nTimed out after {timeout}s\n")
            raise RuntimeError(f"{label} exceeded {timeout}s. See {path.name}") from exc
        output = self._redact(completed.stdout)
        path.write_text(output)
        if completed.returncode not in allowed:
            lines = [line.strip()[:350] for line in output.splitlines() if line.strip()]
            raise RuntimeError(f"{label} exited {completed.returncode}. {' '.join(lines[-2:])} See {path.name}")
        return completed

    def forge(self, label, contract, chain=None, args=(), env=None, allowed=(0,), timeout=480):
        cmd = ["forge", "script", contract, *args, "--non-interactive", "-j", "2"]
        if chain:
            self.require_pin(chain)
            cmd += ["--fork-url", self.rpc[chain], "--fork-block-number", str(self.pins[chain]["block"]),
                    "--rpc-timeout", "90", "--fork-retries", "3"]
        return self.command(label, cmd, env=env, allowed=allowed, timeout=timeout)

    def check(self, slug, callback):
        if slug in self._rows:
            raise ValueError(f"Duplicate release check {slug}")
        self._current_logs = []
        start = monotonic()
        print(f"Running {slug}", flush=True)
        try:
            detail = callback()
            if not isinstance(detail, str) or not detail.strip():
                raise ValueError("The check returned no results")
            status = "passed"
        except Blocked as exc:
            status, detail = "blocked", str(exc)
        except Exception as exc:
            status, detail = "inconclusive", f"{type(exc).__name__}: {exc}"
        detail = self._redact(detail)
        self._rows[slug] = dict(status=status, detail=detail, seconds=round(monotonic() - start, 2),
                                logs=list(self._current_logs))
        print(f"  {status.upper()}  {detail}", flush=True)
        self.report()

    def combined(self, chain):
        from release_blockers_financial import backing_inputs
        self.require_plan()
        self.require_pin(chain)
        # This run's receipt-verified census is shared with the independent wallet rehearsal.
        inventory = json.loads((self.out / f"{chain}-factory-accounts.json").read_text())
        if inventory["blockHash"].lower() != self.pins[chain]["hash"].lower():
            raise ValueError("Wallet inventory does not match the selected fork")
        backing = backing_inputs(self, chain)
        accounts = inventory["accounts"]
        args = ["--sig", "run(string,bytes32,address[],bytes32[],bytes32)", self.plan, self.digest,
                "[" + ",".join(accounts) + "]", "[" + ",".join(backing["orgIds"]) + "]", backing["reconciliation"]]
        sim = self.forge("combined-" + chain, "script/upgrades/RehearseSecuritySequence.s.sol:RehearseSecuritySequence",
                         chain, args=args, timeout=900)
        from release_rehearsals import number
        wallets = number(sim.stdout, "walletsChecked", "uint256")
        followers = number(sim.stdout, "followers", "uint256")
        funding = number(sim.stdout, "modeledTopUp", "uint256")
        if wallets != len(accounts) or followers < 1 or funding != backing["shortfall"]:
            raise ValueError("Combined rehearsal disagrees with the pinned inventory")
        routers = re.findall(r"^modeledRouter: address (0x[0-9a-fA-F]{40})$", sim.stdout, re.MULTILINE)
        if len(routers) != 1:
            raise ValueError("Missing combined router result")
        if int(routers[0], 16) == 0:
            self.blocked("The combined fork kept its old AuthorityRouter because the replacement could not "
                         "preserve all registered bindings and both known readers. See the router gate.")
        return (f"On one fork: staged 25 candidates, upgraded {followers} Executor proxies, switched the factory, "
                f"switched registered router readers to {routers[0]}, reconciled treasuries, "
                f"modeled {funding} wei of EntryPoint backing, migrated {wallets} wallets, "
                "and rechecked the release state.")

    def counts(self):
        states = [item["status"] for item in self._rows.values()]
        return {state: states.count(state) for state in ("passed", "blocked", "inconclusive")}

    def report(self, final=False):
        counts = self.counts()
        status = "incomplete"
        if final:
            if not self._rows or counts["inconclusive"]:
                status = "inconclusive"
            elif counts["blocked"]:
                status = "blocked"
            else:
                status = "passed"
        result = dict(status=status, completed=final, counts=counts, scope="fork rehearsal at exact block hashes",
                      started=self.started, pins=self.pins, reviewedPlanSha256=self.digest,
                      candidatePlanSha256=self.digest if self._plan_ok else None, checks=self._rows)
        temp = self.out / "report.tmp"
        temp.write_text(json.dumps(result, indent=2) + "\n")
        temp.replace(self.out / "report.json")
        return status

    def verify_pin(self, net):
        row = self.pins[net]
        height = row["block"]
        if type(height) is not int or height <= 0 or not re.fullmatch(r"0x[0-9a-fA-F]{64}", row["hash"]):
            raise ValueError("Expected a numeric height and a full block hash")
        for url in dict.fromkeys((self.rpc[net], self.log_rpc[net])):
            Chain(url).pinned(height, row["hash"], NETWORKS[net])
        self._checked_chains.add(net)
        return f"Finalized {net} block {height} matches {row['hash']}"

    def prepare_plan(self, build):
        # Only a source-identical, digest-verified package may be reused. The cache has
        # no authority to select a release. It stores compiler input/output, not a verdict.
        cache = ROOT / "cache-production" / "release-rehearsal" / "compiler.json"
        if build is not None:
            compilation = load_compilation(build)
            payload = self._candidate_bytes(compilation)
        else:
            payload = None
            if cache.is_file():
                try:
                    payload = self._candidate_bytes(json.loads(cache.read_bytes()))
                except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError):
                    pass
            if payload is None:
                with tempfile.TemporaryDirectory(prefix="compile-", dir=self.out) as folder:
                    folder = Path(folder)
                    self.command("build-candidates", ["forge", "build", "src", "-j", "2", "--ast", "--build-info",
                                 "--extra-output", "storageLayout", "--out", folder / "out",
                                 "--cache-path", folder / "cache"], timeout=1200)
                    compilation = load_compilation(folder / "out")
                    payload = self._candidate_bytes(compilation)
                    cache.parent.mkdir(parents=True, exist_ok=True)
                    with tempfile.NamedTemporaryFile(dir=cache.parent, delete=False) as staging:
                        staged = Path(staging.name)
                        try:
                            staging.write(next((folder / "out/build-info").glob("*.json")).read_bytes())
                        except BaseException:
                            staged.unlink(missing_ok=True)
                            raise
                    staged.replace(cache)
        (ROOT / self.plan).write_bytes(payload)
        (self.out / "plan.json").write_bytes(payload)
        self._plan_ok = True
        return f"Verified current sources and the 25-candidate production package, SHA-256 {self.digest}"

    def _candidate_bytes(self, compilation):
        sources = compilation["input"]["sources"]
        expected_sources = {str(p.relative_to(ROOT)) for p in (ROOT / "src").rglob("*.sol")}
        if {name for name in sources if name.startswith("src/")} != expected_sources:
            raise ValueError("Candidate compiler input does not inventory the current source tree")
        for name, src in sources.items():
            file = (ROOT / name).resolve()
            if not file.is_relative_to(ROOT) or file.read_bytes() != src["content"].encode():
                raise ValueError(f"Compiler input differs from the checkout for {name}")
        payload = (json.dumps(make_plan(compilation, VERSIONS, "protocol-security-1"), indent=2) + "\n").encode()
        observed = "0x" + hashlib.sha256(payload).hexdigest()
        if observed != self.digest:
            raise ValueError(f"Generated plan {observed} differs from reviewed {self.digest}")
        if (CONFIG / "protocol-security-candidates.json").read_bytes() != payload:
            raise ValueError("Bundled Forge release plan differs from the source-built candidate package")
        return payload


class ReleaseParser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        self.exit(1, f"{self.prog}: {message}\n")


def arguments():
    parser = ReleaseParser(description=__doc__)
    parser.add_argument("--pins", type=Path, help="reviewed JSON object with block and hash for arbitrum, gnosis, base")
    parser.add_argument("--build-dir", type=Path, help="reuse one verified full production build with build-info")
    parser.add_argument("--output-root", type=Path, default=ROOT / ".context/release-rehearsals",
                        help="parent for unique per-run directories")
    return parser.parse_args()


def execute(args):
    pins = json.loads(args.pins.read_text()) if args.pins else AUDITED
    if not isinstance(pins, dict) or set(pins) != set(NETWORKS):
        raise ValueError("Supply exactly arbitrum, gnosis and base pins")
    rpc = {n: os.getenv(n.upper() + "_ARCHIVE") or u for n, u in DEFAULT_RPC.items()}
    log_rpc = {n: os.getenv(n.upper() + "_LOG_RPC") or DEFAULT_LOG_RPC.get(n, rpc[n]) for n in NETWORKS}
    for url in (*rpc.values(), *log_rpc.values()):
        if urlsplit(url).scheme not in ("http", "https") or not urlsplit(url).hostname:
            raise ValueError("Archive and log endpoints must be HTTP(S) URLs")
    args.output_root.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix=datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ-"),
                                dir=args.output_root.resolve()))
    print(f"Fork rehearsal report: {out / 'report.json'}", flush=True)
    with tempfile.TemporaryDirectory(prefix=".release-rehearsal-", dir=CONFIG) as scratch:
        ctx = ReleaseRun(pins, rpc, log_rpc, out, Path(scratch))
        ctx.report()
        for n in NETWORKS:
            ctx.check(n + "-snapshot", lambda n=n: ctx.verify_pin(n))
        ctx.check("candidate-plan", lambda: ctx.prepare_plan(args.build_dir))
        from release_rehearsals import run_rehearsals
        from release_blockers_financial import run_financial
        from release_blockers_governance import run_governance
        for group in (run_rehearsals, run_financial, run_governance):
            prior = len(ctx._rows)
            try:
                group(ctx)
                if len(ctx._rows) == prior:
                    raise ValueError("Group scheduled no checks")
            except Exception as exc:
                def failed(error=exc):
                    raise RuntimeError(f"{group.__name__} did not complete: {error}")
                ctx.check(group.__name__ + "-incomplete", failed)
        for n in ("arbitrum", "gnosis"):
            ctx.check(n + "-combined-sequence", lambda n=n: ctx.combined(n))
        for n in NETWORKS:
            ctx.check(n + "-final-header", lambda n=n: ctx.verify_pin(n))
        verdict = ctx.report(final=True)
    counts = ctx.counts()
    print(f"Fork rehearsal {verdict.upper()}. {counts['passed']} passed, {counts['blocked']} blocked, "
          f"{counts['inconclusive']} inconclusive. Full results: {out / 'report.json'}", flush=True)
    return {"passed": 0, "blocked": 2, "inconclusive": 1}[verdict]


if __name__ == "__main__":
    try:
        os.environ["FOUNDRY_DISABLE_NIGHTLY_WARNING"] = "1"
        args = arguments()
        args.pins = args.pins.resolve() if args.pins else None
        args.build_dir = args.build_dir.resolve() if args.build_dir else None
        args.output_root = args.output_root.resolve()
        os.chdir(ROOT)
        sys.exit(execute(args))
    except (OSError, KeyError, ValueError, TypeError, subprocess.SubprocessError) as exc:
        print(f"Rehearsal incomplete: {exc}", file=sys.stderr)
        sys.exit(1)
