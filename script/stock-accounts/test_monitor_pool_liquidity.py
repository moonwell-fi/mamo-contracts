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


class RealInspectMonitorTests(unittest.TestCase):
    # Only HTTP and offline ABI encoding are faked; main, Rpc, Chain, settings and
    # inspect all run normally against ordinary pool observations.
    def snapshot(self, observe=None, quotes=None):
        quote_calls = []
        q = 1 << 128
        observe_ok = abi(64, 192, 3, 0, 0, 0, 3, 0,
                         1800 * q // 10**12, 1980 * q // 10**12)
        values = {'priceChecker()': abi(1), 'asset()': abi(2),
                  'twapWindow()': abi(180), 'baselineWindow()': abi(1800),
                  'minHarmonicLiquidity()': abi(10**11), 'maxTwapDeviationTicks()': abi(2000),
                  'allTokens()': abi(32, 1, 123), 'tokenConfig(address)': abi(1, 0, 456, 0),
                  'slot0()': abi(1, 0, 0, 1981, 1981, 0, 1)}
        quote_values = quotes or [abi(100), abi(100)]

        def opened(request, **_):
            body = json.loads(request.data)
            self.assertEqual(body['method'], 'eth_call')
            tx, block = body['params']
            self.assertEqual(block, '0x7b')
            sig, args = json.loads(tx['data'])
            if sig == 'observe(uint32[])':
                self.assertEqual(args, ['[1980,180,0]'])
                response = observe_ok if observe is None else observe
            elif sig.startswith('getExpectedOut'):
                direction = 0 if args[1] == monitor.listing.addr_word(123) else 1
                quote_calls.append(direction)
                response = quote_values[direction]
            elif sig == 'decimals()':
                response = abi(6 if tx['to'] == monitor.listing.addr_word(2) else 8)
            else:
                response = values[sig]
            if isinstance(response, Exception):
                raise response
            envelope = response if isinstance(response, dict) else {'result': response}
            return io.StringIO(json.dumps(envelope))

        output = io.StringIO()
        with patch.object(monitor.sys, 'argv', ['monitor', '--to-block', '123']), \
             patch.dict(monitor.os.environ, {'BASE_RPC_URL': 'https://fixture.invalid'}), \
             patch('builtins.open', mock_open(read_data='[{"name":"STOCK_ACCOUNT_REGISTRY","addr":"registry"}]')), \
             patch.object(monitor.listing.urllib.request, 'urlopen', side_effect=opened), \
             patch.object(monitor.listing.time, 'sleep'), \
             patch.object(monitor.listing, 'calldata', side_effect=lambda sig, *args: json.dumps([sig, args])), \
             patch.object(monitor.listing, 'cast', side_effect=lambda _, sig: {
                 'LiquidityBelowFloor': '0x11111111', 'ZeroLiquidityInWindow': '0x22222222',
                 'TwapDeviatesFromBaseline': '0x33333333', 'InsufficientObservations': '0x44444444'
             }[sig.split('(')[0]]), \
             contextlib.redirect_stdout(output):
            code = monitor.main()
        self.assertEqual(set(quote_calls), {0, 1})
        return code, json.loads(output.getvalue())

    def test_real_inspect_healthy(self):
        code, row = self.snapshot()
        self.assertEqual((code, row['status']), (0, 'OK'))
        self.assertEqual(row['cardinalityNext'], 1981)

    def test_truncated_quote_in_either_direction_is_incomplete(self):
        for direction in (0, 1):
            for failure in ('0x12', '0x00'):
                with self.subTest(direction=direction, failure=failure):
                    quotes = [abi(100), abi(100)]
                    quotes[direction] = failure
                    code, row = self.snapshot(quotes=quotes)
                    self.assertEqual((code, row['status']), (2, 'INCOMPLETE'))
                    self.assertEqual(row['quoteError'], 'ValueError')
                    self.assertEqual(row['errors'], [])

    def test_full_width_zero_quote_in_either_direction_is_alert(self):
        for direction in (0, 1):
            with self.subTest(direction=direction):
                quotes = [abi(100), abi(100)]
                quotes[direction] = abi(0)
                code, row = self.snapshot(quotes=quotes)
                self.assertEqual((code, row['status']), (1, 'ALERT'))
                self.assertEqual(row['errors'], ['ZeroQuote'])
                self.assertNotIn('quoteError', row)

    def test_observe_revert_and_insufficient_observations_alert(self):
        for error in ({'code': 3, 'message': 'execution reverted'},
                      {'code': -32000, 'message': 'execution reverted: OLD'}):
            with self.subTest(error=error):
                code, row = self.snapshot({'error': error}, [self.quote_revert()] * 2)
                self.assertEqual((code, row['status']), (1, 'ALERT'))
                self.assertIn('PoolProbeReverted', row['errors'])
                self.assertEqual(row['errors'].count('InsufficientObservations'), 2)
                self.assertNotIn('probeError', row)

    @staticmethod
    def quote_revert():
        return {'error': {'code': 3, 'data': '0x44444444'}}

    def test_unavailable_observe_even_with_checker_reverts_is_incomplete(self):
        failures = [TimeoutError('timeout'), {}, {'result': None},
                    {'error': {'code': -32000, 'message': 'upstream unavailable'}},
                    '0x', '0x12', '0x' + 'z' * 64]
        for failure in failures:
            with self.subTest(failure=str(failure)):
                code, row = self.snapshot(failure, [self.quote_revert()] * 2)
                self.assertEqual((code, row['status']), (2, 'INCOMPLETE'))
                self.assertIn('PoolProbeUnavailable', row['errors'])
                self.assertEqual(row['errors'].count('InsufficientObservations'), 2)

    def test_observe_revert_with_either_missing_quote_is_incomplete(self):
        for direction in (0, 1):
            for failure in (TimeoutError('timeout'), {}, {'result': None}, '0x'):
                with self.subTest(direction=direction, failure=str(failure)):
                    quotes = [self.quote_revert()] * 2
                    quotes[direction] = failure
                    code, row = self.snapshot(self.quote_revert(), quotes)
                    self.assertEqual((code, row['status']), (2, 'INCOMPLETE'))


class ScalarAbiTests(unittest.TestCase):
    def decode(self, response):
        chain = monitor.listing.Chain(None, 'latest')
        with patch.object(chain, 'call', return_value=response):
            return chain.u('checker', 'value()')

    def test_rejects_malformed_scalar(self):
        invalid = [None, False, 0, 100, [], {}, abi(0).encode(),
                   '', '0x', '0x12', '0x00', '0x' + '0' * 63,
                   '0x' + '0' * 65, abi(1, 2), '0' * 64,
                   '0X' + '0' * 64, ' ' + abi(0), abi(0) + '\n',
                   '0x' + '0' * 63 + ' ', '0x' + '0' * 63 + 'g',
                   '0x+' + '0' * 63, '0x-' + '0' * 63,
                   '0x' + '0' * 62 + '_1', '0x' + '\uff10' * 64]
        for response in invalid:
            with self.subTest(response=response):
                with self.assertRaises(ValueError):
                    self.decode(response)

    def test_accepts_exact_uint256(self):
        for value in (0, 1, 100, 2**256 - 1):
            for response in (abi(value), '0x' + abi(value)[2:].upper()):
                with self.subTest(response=response):
                    self.assertEqual(self.decode(response), value)


if __name__ == '__main__': unittest.main()
