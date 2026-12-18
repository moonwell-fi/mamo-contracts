"""Ordinary source-routing and RPC fixtures; no network calls."""
import contextlib
import io
import json
import unittest
from unittest.mock import patch, mock_open
from test_monitor_pool_liquidity import monitor, abi

listing = monitor.listing


class RecheckChain:
    def __init__(self, failure=None):
        self.quotes = []
        self.failure = failure

    def ts(self, _): return 1000
    def addr(self, _, sig):
        if sig == 'asset()': return 'asset'
        if sig == 'priceChecker()': return 'checker'
        raise AssertionError('irrelevant pool access: ' + sig)
    def call(self, _, sig, *args):
        if sig == 'tokenConfig(address)': return abi(1, 1, 0, 789)
        raise AssertionError(sig)
    def code(self, _): return '0x1234'
    def u(self, to, sig, *args):
        if sig == 'paused()': return 0
        if sig == 'decimals()': return 18 if to == 'token' else 6
        if sig.startswith('getExpectedOut'):
            self.quotes.append(args)
            if self.failure: raise self.failure
            return 100
        raise AssertionError('irrelevant PoolTwap check: ' + sig)


class RecheckTests(unittest.TestCase):
    def test_normal_entry_point_chainlink_without_pool_or_listing_dependencies(self):
        for failure, pool in ((None, []),
                              (listing.RpcError({'code': 3, 'message': 'execution reverted'}), []),
                              (None, ['--pool', '0x' + '9' * 40])):
            chain = RecheckChain(failure)
            with patch.object(listing.sys, 'argv', ['listing', 'token', '--recheck', '--to-block', '123'] + pool), \
                 patch.dict(listing.os.environ, {'BASE_RPC_URL': 'fixture'}), \
                 patch('builtins.open', mock_open(read_data='[{"name":"STOCK_ACCOUNT_REGISTRY","addr":"registry"}]')), \
                 patch.object(listing, 'Chain', return_value=chain), \
                 patch.object(listing, 'cast', side_effect=lambda _, token: token), \
                 contextlib.redirect_stdout(output := io.StringIO()), self.assertRaises(SystemExit) as result:
                listing.main()
            self.assertEqual(result.exception.code, 1 if failure or pool else 0)
            if pool:
                self.assertIn('--pool is not supported for Chainlink recheck', output.getvalue())
            self.assertEqual(chain.quotes, [(10**18, 'token', 'asset'), (10**6, 'asset', 'token')])

    def test_rpc_preserves_revert_and_transport(self):
        cases = [({'error': {'code': 3, 'message': 'execution reverted', 'data': '0x1234'}}, True),
                 ({'error': {'code': -32000, 'message': 'execution reverted', 'data': '0x1234'}}, True),
                 ({'error': {'code': -32000, 'message': 'upstream unavailable'}}, False),
                 ({}, False), ({'result': None}, False)]
        for response, reverted in cases:
            with self.subTest(response=response), \
                 patch.object(listing.urllib.request, 'urlopen') as opened, \
                 patch.object(listing.time, 'sleep'), self.assertRaises(listing.RpcError) as caught:
                opened.return_value.__enter__.return_value = io.StringIO(json.dumps(response))
                listing.Rpc('https://fixture.invalid')('eth_call', [], tries=1)
            self.assertEqual(caught.exception.is_revert, reverted)
            self.assertEqual(caught.exception.transport, not reverted)
            if reverted:
                self.assertEqual(caught.exception.data, '0x1234')

    def test_rpc_timeout_is_transport(self):
        with patch.object(listing.urllib.request, 'urlopen', side_effect=TimeoutError), \
             patch.object(listing.time, 'sleep'), self.assertRaises(listing.RpcError) as caught:
            listing.Rpc('https://fixture.invalid')('eth_call', [], tries=1)
        self.assertTrue(caught.exception.transport)


if __name__ == '__main__': unittest.main()
