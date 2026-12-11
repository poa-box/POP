import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "upgrades"))
import rehearse_protocol_release as release
import release_blockers_financial as backing
from release_rehearsals import complete_logs, treasury, treasury_pin_readiness


class ReleaseReportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.out = Path(self.tmp.name)
        self.run_ctx = release.ReleaseRun(release.AUDITED, release.DEFAULT_RPC, release.DEFAULT_RPC,
                                          self.out, release.CONFIG)

    def read(self):
        return json.loads((self.out / "report.json").read_text())

    @patch.dict(os.environ, {}, clear=True)
    def test_default_backing_rechecks_two_providers_and_uses_only_matching_bundled_headers(self):
        inventory = json.loads(backing.FORK_SNAPSHOTS.read_bytes())
        context = release.ReleaseRun(release.AUDITED, release.DEFAULT_RPC, release.DEFAULT_LOG_RPC,
                                     self.out, release.CONFIG)
        context._checked_chains.update(("arbitrum", "gnosis"))
        context._plan_ok = True
        for network, row in inventory.items():
            self.assertEqual(context.pins[network], {"block": row["blockNumber"], "hash": row["blockHash"]})
            with patch.object(backing, "registered_since", return_value=row["orgIds"]) as scan:
                data = backing.backing_inputs(context, network)
            self.assertEqual(data["shortfall"], row["shortfall"])
            self.assertEqual(data["reconciliation"], row["reconciliation"])
            self.assertEqual({call.args[0] for call in scan.call_args_list},
                             {release.DEFAULT_LOG_RPC[network], release.DEFAULT_RPC[network]})
            with patch.object(backing, "registered_since", return_value=[]):
                with self.assertRaisesRegex(ValueError, "inventory is incomplete"):
                    backing.backing_inputs(context, network)
        altered = self.out / "fork.json"
        altered.write_bytes(backing.FORK_SNAPSHOTS.read_bytes() + b"\n")
        with patch.object(backing, "FORK_SNAPSHOTS", altered):
            with self.assertRaisesRegex(ValueError, "unreviewed bundled"):
                backing.backing_inputs(context, "gnosis")

    @patch.dict(os.environ, {}, clear=True)
    def test_historical_and_external_backing_remain_available(self):
        baseline = json.loads(backing.DEFAULT_BACKING.read_bytes())["gnosis"]
        context = self.run_ctx
        context.pins = {"gnosis": {"hash": baseline["blockHash"], "block": baseline["blockNumber"]}}
        context._checked_chains.add("gnosis")
        context._plan_ok = True
        with patch.object(backing, "registered_since") as scan:
            self.assertEqual(backing.backing_inputs(context, "gnosis"), baseline)
        scan.assert_not_called()
        pin = {"block": release.AUDITED["gnosis"]["block"] + 1, "hash": "0x" + "12" * 32}
        context.pins = {"gnosis": pin}
        with self.assertRaisesRegex(ValueError, "Supply PAYMASTER_BACKING_SNAPSHOTS"):
            backing.backing_inputs(context, "gnosis")
        data = dict(baseline, blockNumber=pin["block"], blockHash=pin["hash"])
        other = self.out / "backing.json"
        other.write_text(json.dumps({"gnosis": data}))
        env = {"PAYMASTER_BACKING_SNAPSHOTS": str(other), "GNOSIS_PAYMASTER_LOG_RPC": "https://log.test",
               "GNOSIS_PAYMASTER_INDEPENDENT_RPC": "https://independent.test"}
        with patch.dict(os.environ, env), patch.object(backing, "registered_since", return_value=data["orgIds"]) as scan:
            self.assertEqual(backing.backing_inputs(context, "gnosis"), data)
        self.assertEqual({call.args[0] for call in scan.call_args_list},
                         {"https://log.test", "https://independent.test"})

    def test_log_scan_splits_capped_ranges_and_fails_on_unresolved_or_foreign_logs(self):
        reader = Mock()
        reader.logs.side_effect = [ValueError("exceed maximum block range: 50000"),
                                   [{"blockNumber": "0x5"}], [{"blockNumber": "0x7"}]]
        self.assertEqual(complete_logs(reader, "registry", ["event"], 4, 7),
                         [{"blockNumber": "0x5"}, {"blockNumber": "0x7"}])
        self.assertEqual([call.args[-2:] for call in reader.logs.call_args_list], [(4, 7), (4, 5), (6, 7)])
        reader.logs.side_effect = [[{"blockNumber": "0x4"}] * 1000, [{"blockNumber": "0x5"}]]
        with self.assertRaisesRegex(ValueError, "truncated"):
            complete_logs(reader, "registry", ["event"], 4, 4)
        with self.assertRaisesRegex(ValueError, "outside"):
            complete_logs(reader, "registry", ["event"], 4, 4)

    def test_blocker_survives_hypothetical_success_and_errors_take_precedence(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.run_ctx.check("backing", lambda: self.run_ctx.blocked("Deposit is short"))
            self.run_ctx.check("funding-rehearsal", lambda: "Activation passed after a fork-only deposit")
            self.assertFalse(self.read()["completed"])
            self.assertEqual(self.run_ctx.report(final=True), "blocked")
            self.run_ctx.check("unverified-network", lambda: self.run_ctx.require_pin("base"))
        self.assertEqual(self.run_ctx.report(final=True), "inconclusive")
        self.assertEqual(self.read()["checks"]["backing"]["status"], "blocked")

    def test_one_failed_endpoint_keeps_that_network_unverified(self):
        reader = self.run_ctx
        reader.log_rpc = {**release.DEFAULT_RPC, "arbitrum": "https://example.invalid/archive"}
        with patch.object(release.Chain, "pinned", side_effect=[None, ValueError("wrong block")]):
            with self.assertRaises(ValueError):
                reader.verify_pin("arbitrum")
        with self.assertRaises(ValueError):
            reader.require_pin("arbitrum")

    def test_command_rejects_submission_flags_before_start(self):
        with patch.object(release.subprocess, "run") as start:
            for flag in ("--broadcast", "--broadcast=true", "--resume"):
                with self.assertRaises(ValueError):
                    self.run_ctx.command("attempt", ["forge", "script", "Example", flag])
        start.assert_not_called()

    def test_rpc_credentials_stay_out_of_saved_evidence(self):
        url = "https://key:password@example.invalid/private-token?auth=abc"
        self.run_ctx.command("provider-error", [sys.executable, "-c", "import sys; print(sys.argv[1])", url])
        self.assertNotIn("private-token", (self.out / "provider-error.log").read_text())

    def test_missing_or_duplicate_treasury_records_do_not_clear_the_gate(self):
        result = """
projectCommitments: uint256 2
distributionDeficits: uint256 0
TaskManager 3
PaymentManager 0
Organizations inspected 1
"""
        record = "Project allocation 0x1111111111111111111111111111111111111111 1 0x2222222222222222222222222222222222222222 100 0 modeled\n"
        for observed in (record, record + record):
            with patch("release_rehearsals.simulation", return_value=result + observed):
                with self.assertRaisesRegex(ValueError, "treasury|census|record|inventory|commitments"):
                    treasury(self.run_ctx, "arbitrum", {})

    def test_static_treasury_stays_blocked_even_with_no_observed_balance(self):
        result = """
projectCommitments: uint256 0
distributionDeficits: uint256 0
staticExceptions: uint256 1
Static treasury exceptions 1
TaskManager migrated proxies 8
PaymentManager migrated proxies 9
TaskManager 656
PaymentManager 5
Organizations inspected 9
"""
        record = ("Excluded static treasury TaskManager " + " ".join(["0x" + "1" * 40, "0x" + "2" * 40, "0x" + "3" * 40])
                  + " 0 0")
        for records in ("", record + "\n" + record):
            with patch("release_rehearsals.simulation", return_value=result + records):
                with self.assertRaisesRegex(ValueError, "treasury census"):
                    treasury(self.run_ctx, "gnosis", {})
        verified = {}
        with patch("release_rehearsals.simulation", return_value=result + record):
            treasury(self.run_ctx, "gnosis", verified)
        with self.assertRaisesRegex(release.Blocked, "Decentral Park"):
            treasury_pin_readiness(self.run_ctx, "gnosis", verified)


if __name__ == "__main__":
    unittest.main()
