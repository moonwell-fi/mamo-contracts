import contextlib
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch, mock_open

spec = importlib.util.spec_from_file_location("monitor", Path(__file__).with_name("monitor-pool-liquidity.py"))
monitor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(monitor)


def abi(*words):
    return "0x" + "".join('%064x' % w for w in words)


class Chain:
    def __init__(self, quote_error=False, source=0):
        self.quote_error = quote_error
        self.source = source
    def addr(self, _, sig): return '0x' + ('1' if sig == 'priceChecker()' else '2')*40
    def call(self, _, sig, *args):
        if sig == 'allTokens()': return abi(32, 1, 123)
        if sig == 'tokenConfig(address)': return abi(1, self.source, 456, 0)
        raise AssertionError(sig)
    def u(self, _, sig, *args):
        if self.quote_error: raise monitor.listing.RpcError({'code': 3, 'data': self.quote_error if isinstance(self.quote_error, str) else '0xdeadbeef'})
        return 100


class MonitorTests(unittest.TestCase):
    def run_snapshot(self, chain=None, result=None, settings_error=False):
        output = io.StringIO()
        with patch.object(monitor.sys, 'argv', ['monitor', '--to-block', '123']), \
             patch.dict(monitor.os.environ, {'BASE_RPC_URL': 'fixture'}), \
             patch('builtins.open', mock_open(read_data='[{"name":"STOCK_ACCOUNT_REGISTRY","addr":"registry"}]')), \
             patch.object(monitor.listing, 'Chain', return_value=chain or Chain()), \
             patch.object(monitor.listing, 'cast', side_effect=lambda _, sig: {'LiquidityBelowFloor':'0x11111111', 'ZeroLiquidityInWindow':'0x22222222', 'TwapDeviatesFromBaseline':'0x33333333', 'InsufficientObservations':'0x44444444'}[sig.split('(')[0]]), \
             patch.object(monitor, 'settings', side_effect=ValueError('legacy') if settings_error else None,
                          return_value=(180, 1800, 10**11, 2000)), \
             patch.object(monitor, 'inspect', return_value=result or {'errors': [], 'nearFloor': False}), \
             contextlib.redirect_stdout(output):
            code = monitor.main()
        return code, [json.loads(line) for line in output.getvalue().splitlines()]

    def test_success_exit(self):
        code, rows = self.run_snapshot()
        self.assertEqual(code, 0)
        self.assertEqual(rows[0]['block'], 123)
        self.assertEqual(rows[0]['status'], 'OK')

    def test_two_x_alert_exit(self):
        self.assertEqual(self.run_snapshot(result={'errors': [], 'nearFloor': True})[0], 1)

    def test_unknown_checker_revert_never_passes(self):
        code, rows = self.run_snapshot(chain=Chain(quote_error=True))
        self.assertEqual(code, 1)
        self.assertIn('CheckerRevertedUnknown', rows[0]['errors'])

    def test_three_checker_errors_named(self):
        for selector, name in [('0x11111111', 'LiquidityBelowFloor'),
                               ('0x22222222', 'ZeroLiquidityInWindow'),
                               ('0x33333333', 'TwapDeviatesFromBaseline')]:
            code, rows = self.run_snapshot(chain=Chain(quote_error=selector))
            self.assertEqual(code, 1)
            self.assertIn(name, rows[0]['errors'])

    def test_either_quote_unavailable_is_incomplete(self):
        for direction in (0, 1):
            for error in (monitor.listing.RpcError('timeout', transport=True),
                          TimeoutError('timeout'), ValueError('missing response')):
                with self.subTest(direction=direction, error=type(error).__name__):
                    chain = Chain()
                    calls = iter([error if direction == i else 100 for i in range(2)])
                    def quote(*_):
                        value = next(calls)
                        if isinstance(value, Exception):
                            raise value
                        return value
                    chain.u = quote
                    code, rows = self.run_snapshot(chain=chain)
                    self.assertEqual(code, 2)
                    self.assertEqual(rows[0]['status'], 'INCOMPLETE')

    def test_revert_on_either_quote_is_alert(self):
        for direction in (0, 1):
            chain = Chain()
            calls = iter([direction == i for i in range(2)])
            def quote(*_):
                if next(calls):
                    raise monitor.listing.RpcError({'code': 3, 'data': '0xdeadbeef'})
                return 100
            chain.u = quote
            code, rows = self.run_snapshot(chain=chain)
            self.assertEqual(code, 1)
            self.assertEqual(rows[0]['status'], 'ALERT')

    def test_legacy_incomplete(self):
        self.assertEqual(self.run_snapshot(settings_error=True)[0], 2)

    def test_chainlink_not_treated_as_stock_pool(self):
        self.assertEqual(self.run_snapshot(chain=Chain(source=1))[0], 2)  # no eligible pools


if __name__ == '__main__': unittest.main()
