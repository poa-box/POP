from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "upgrades"))
from verify_legacy_route_queue import BASELINE_HEIGHT, RETIREMENTS, aligned_pins, verify_retirements


class HeaderChain:
    def __init__(self, height, interval):
        self.height = height
        self.interval = interval

    def block(self, height):
        n = self.height if height == "finalized" else height
        assert 0 <= n <= self.height
        return n, hex(n), self.interval * n


class LegacyRouteRetirementTests(unittest.TestCase):
    def test_automatic_pins_are_finalized_and_close_the_timestamp_gap(self):
        home = HeaderChain(BASELINE_HEIGHT + 900, 1)
        for difference in (-100, 0, 100):
            remote = HeaderChain((home.height + difference) // 5, 5)
            with self.subTest(remote_head=remote.height):
                src, dst = aligned_pins(home, remote)
                self.assertLessEqual(src[2], dst[2])
                self.assertLess(dst[2], home.block("finalized")[2])
                self.assertGreater(home.block(src[0] + 1)[2], dst[2])
                self.assertLessEqual(dst[0], remote.height)

    def test_only_exact_pending_transactions_are_retirable(self):
        pending = [dict(messageId=k, sourceTx=v, delivered=False) for k, v in RETIREMENTS.items()]
        verify_retirements(pending + [dict(messageId="another", sourceTx="other", delivered=True)])
        changed = dict(pending[0], sourceTx="different")
        for inventory in (pending[1:], [changed, *pending[1:]],
                          [*pending, dict(messageId="another", sourceTx="other", delivered=False)]):
            with self.subTest(inventory=inventory), self.assertRaises(ValueError):
                verify_retirements(inventory)
