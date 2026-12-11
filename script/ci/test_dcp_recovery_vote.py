import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "upgrades"))
import dcp_recovery_vote as recovery


class DCPRecoveryVoteTests(unittest.TestCase):
    def test_discovery_accepts_legacy_or_minimum_duration_from_the_original_signer(self):
        block = recovery.CHECKPOINT + 1
        head = {"number": hex(block)}
        plan = json.loads((recovery.ROOT / "script/config/decentral-park-recovery.json").read_text())["remove"]
        current = plan["transaction"]["data"]
        legacy, = recovery.reviewed_creation_inputs("remove", plan) - {current}
        with self.assertRaisesRegex(recovery.RecoveryError, "10-minute"):
            recovery.reviewed_creation_inputs("remove", {**plan, "transaction": {"data": legacy}})
        created = recovery.topic("NewProposal(uint256,bytes,bytes32,uint8,uint64,uint64)")
        events = [
            {
                "data": recovery.word(pid), "transactionHash": recovery.word(pid),
                "blockHash": recovery.word(42), "blockNumber": hex(block), "topics": [created],
            }
            for pid in (14, 15)
        ]

        payloads = dict.fromkeys((14, 15), current)
        signers = {14: recovery.EXECUTOR, 15: recovery.PROPOSER}

        def original_tx(_, params):
            tx_hash = params[0]
            pid = int(tx_hash, 16)
            return {"from": signers[pid], "to": recovery.GOV, "input": payloads[pid],
                    "hash": tx_hash, "blockHash": recovery.word(42)}

        with patch.object(recovery, "rpc", side_effect=original_tx), patch.object(recovery, "read_int", return_value=16):
            with patch.object(recovery, "logs", return_value=events):
                self.assertEqual(recovery.discover("remove", plan, head), (15, block, recovery.word(15)))
                payloads[15] = legacy
                self.assertEqual(recovery.discover("remove", plan, head), (15, block, recovery.word(15)))
                signers[14] = recovery.PROPOSER
                with self.assertRaisesRegex(recovery.RecoveryError, "Multiple operator proposals"):
                    recovery.discover("remove", plan, head)
            with patch.object(recovery, "logs", return_value=events[:1]):
                with self.assertRaisesRegex(recovery.RecoveryError, "logs differ"):
                    recovery.discover("remove", plan, head)

    def test_proposer_policy_has_only_its_reviewed_ten_minute_version(self):
        plans = json.loads((recovery.ROOT / "script/config/decentral-park-recovery.json").read_text())
        raw = plans["proposers"]["transaction"]["data"]
        self.assertEqual(recovery.reviewed_creation_inputs("proposers", plans["proposers"]), {raw})
        self.assertEqual(len(plans["proposers"]["options"][0]["calls"]), 2)
        with self.assertRaisesRegex(recovery.RecoveryError, "proposer-permission ballot differs"):
            recovery.reviewed_creation_inputs("proposers", plans["quorum"])

    def test_votes_distinguishes_full_partial_and_no_approval(self):
        events = []
        for voter, approve, reject in ((1, 100, 0), (2, 0, 100), (3, 40, 60)):
            data = recovery.cast("abi-encode", "vote(uint8[],uint8[],uint256[],uint64)",
                                 "[0,1]", f"[{approve},{reject}]", "[100]", "1")
            events.append({"topics": ["0x", recovery.word(14), recovery.word(voter)], "data": data,
                           "transactionHash": recovery.word(voter)})
        with patch.object(recovery, "logs", return_value=events):
            result = recovery.votes((14, 40, None), {"number": hex(55)})
        self.assertEqual([item[0] for item in result.values()], [100, 0, 40])

    def test_successful_outer_receipt_requires_all_three_approval_events(self):
        pid = recovery.word(14)
        approve = recovery.word(0)
        count = recovery.word(4)

        def event(signature, emitter, topics, data):
            return {"topics": [recovery.topic(signature), *topics], "address": emitter, "data": data}

        batch = event("BatchExecuted(uint256,uint256)", recovery.EXECUTOR, [pid], count)
        executed = event("ProposalExecuted(uint256,uint256,uint256)", recovery.GOV, [pid, approve], count)
        winner = event("Winner(uint256,uint256,bool,bool,uint64)", recovery.GOV, [pid, approve],
                       recovery.word(1) + recovery.word(1)[2:] + recovery.word(100)[2:])
        logs = [batch, executed, winner]
        receipt = {"status": "0x1", "logs": logs}
        self.assertTrue(recovery.affirmative_receipt(receipt, 14, 4))
        self.assertFalse(recovery.affirmative_receipt(receipt, 14, 2))
        self.assertFalse(recovery.affirmative_receipt(receipt, 15, 4))
        self.assertFalse(recovery.affirmative_receipt({**receipt, "status": "0x0"}, 14, 4))
        for omitted in logs:
            self.assertFalse(recovery.affirmative_receipt({**receipt, "logs": [e for e in logs if e != omitted]}, 14, 4))


if __name__ == "__main__":
    unittest.main()
