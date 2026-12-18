import unittest
from pool_health import arrays, evaluate, listing_check, settings

Q = 1 << 128


class PoolHealthTests(unittest.TestCase):
    def result(self, liquidity=10**11, next_=1981, tick=0, base=0, baseline=1800, window_liquidity=None):
        w = window_liquidity or liquidity
        return evaluate(180, baseline, 10**11, 2000, next_,
                        [0, base * baseline, base * baseline + tick * 180],
                        [0, baseline * Q // liquidity, baseline * Q // liquidity + 180 * Q // w])

    def test_ring_boundary(self):
        self.assertEqual(self.result()["errors"], [])
        self.assertIn("RingTooSmall", self.result(next_=1980)["errors"])

    def test_live_baseline_changes_target(self):
        self.assertIn("RingTooSmall", self.result(baseline=3600)["errors"])
        self.assertEqual(self.result(baseline=3600, next_=3781)["errors"], [])

    def test_floor_boundary(self):
        self.assertEqual(self.result()["errors"], [])
        self.assertIn("LiquidityBelowFloor", self.result(liquidity=10**11-1)["errors"])

    def test_each_mean_gates(self):
        self.assertIn("LiquidityBelowFloor", self.result(liquidity=10**14, window_liquidity=10**10)["errors"])
        self.assertIn("LiquidityBelowFloor", self.result(liquidity=10**10, window_liquidity=10**14)["errors"])

    def test_warning_boundary(self):
        self.assertTrue(self.result(liquidity=2*10**11)["nearFloor"])
        self.assertFalse(self.result(liquidity=2*10**11+1)["nearFloor"])

    def test_deviation_inclusive_both_sides(self):
        for sign in (-1, 1):
            self.assertEqual(self.result(tick=sign*2000)["errors"], [])
            self.assertIn("TwapDeviatesFromBaseline", self.result(tick=sign*2001)["errors"])

    def test_zero_liquidity_and_wrap(self):
        r = evaluate(180, 1800, 10**11, 2000, 1981, [0,0,0], [0,1,Q+1])
        self.assertIn("ZeroLiquidityInWindow", r["errors"])
        delta = 1980*Q//10**12
        wrapped = evaluate(180,1800,10**11,2000,1981,[0,0,0],
                           [(1<<160)-delta, (1<<160)-180*Q//10**12, 0])
        self.assertEqual(wrapped["errors"], [])

    def test_zero_delta_never_passes(self):
        self.assertIn("InvalidLiquidityDelta", evaluate(180,1800,1,2000,1981,[0,0,0],[0,0,0])["errors"])

    def test_impossible_ring_never_clamps_to_pass(self):
        self.assertIn("UnsupportedHistory", self.result(baseline=65535,next_=65535)["errors"])

    def test_legacy_blocks(self):
        class Legacy:
            def u(self, to, sig):
                if sig == "twapWindow()": return 180
                raise ValueError("no selector")
        class Report:
            failed = False
            def fail(self, *_): self.failed = True
        rep = Report()
        listing_check(Legacy(), rep, "registry", "checker", "stock", "asset", "pool")
        self.assertTrue(rep.failed)

    def test_malformed_observe(self):
        with self.assertRaises(ValueError): arrays("0x")


if __name__ == '__main__':
    unittest.main()
