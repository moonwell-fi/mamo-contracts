#!/usr/bin/env python3
"""One read-only snapshot of live PoolTwap health. JSON lines; 0 healthy, 1 alert, 2 incomplete."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import sys

from pool_health import inspect, settings, words

spec = importlib.util.spec_from_file_location("listing", Path(__file__).with_name("list-token-check.py"))
listing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(listing)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--to-block", type=int)
    parser.add_argument("--addresses", default="addresses/8453.json")
    args = parser.parse_args()
    url = os.environ.get("BASE_RPC_URL")
    if not url:
        print(json.dumps({"status": "INCOMPLETE", "error": "BASE_RPC_URL is not set"}))
        return 2
    rpc = listing.Rpc(url)
    exit_code = 0
    try:
        block = args.to_block or int(rpc("eth_blockNumber", []), 16)
        ch = listing.Chain(rpc, hex(block))
        book = {e["name"]: e["addr"] for e in json.load(open(args.addresses))}
        registry = book["STOCK_ACCOUNT_REGISTRY"]
        checker = ch.addr(registry, "priceChecker()")
        asset = ch.addr(registry, "asset()")
        params = settings(ch, registry, checker)
        tokens = [listing.addr_word(w) for w in words(ch.call(registry, "allTokens()"))[2:]]
    except Exception:
        print(json.dumps({"status": "INCOMPLETE", "error": "legacy/pre-023 checker or unavailable RPC/settings"}))
        return 2
    errors = {listing.cast("sig", sig): sig.split("(")[0] for sig in (
        "LiquidityBelowFloor(address,uint256)", "ZeroLiquidityInWindow(address,uint32)",
        "TwapDeviatesFromBaseline(address,int24,int24)", "InsufficientObservations(address,uint32)")}
    checked = 0
    for token in tokens:
        row = {"block": block, "checker": checker, "token": token}
        try:
            cfg = words(ch.call(registry, "tokenConfig(address)", token))
            if cfg[0] in (0, 3) or cfg[1] != 0:
                continue
            checked += 1
            pool = listing.addr_word(cfg[2])
            row["pool"] = pool
            try:
                row.update(inspect(ch, token, asset, pool, params))
            except listing.RpcError as exc:
                if exc.is_revert:
                    row.update(errors=["PoolProbeReverted"], nearFloor=False)
                else:
                    row.update(errors=["PoolProbeUnavailable"], nearFloor=False, probeError=type(exc).__name__)
                    exit_code = 2
            except Exception as exc:
                row.update(errors=["PoolProbeUnavailable"], nearFloor=False, probeError=type(exc).__name__)
                exit_code = 2
            for amount, src, dst in ((10**8, token, asset), (10**6, asset, token)):
                try:
                    if ch.u(checker, "getExpectedOut(uint256,address,address)", amount, src, dst) == 0:
                        row["errors"].append("ZeroQuote")
                except listing.RpcError as exc:
                    if not exc.is_revert:
                        row["quoteError"] = "RpcUnavailable"
                        exit_code = 2
                        continue
                    encoded = str(exc.data).lower()
                    names = [name for selector, name in errors.items() if selector.lower() in encoded]
                    row["errors"].extend(names or ["CheckerRevertedUnknown"])
                except Exception as exc:
                    row["quoteError"] = type(exc).__name__
                    exit_code = 2
            row["status"] = ("INCOMPLETE" if "probeError" in row or "quoteError" in row else
                             "ALERT" if row["errors"] or row["nearFloor"] else "OK")
            if row["status"] == "ALERT":
                exit_code = max(exit_code, 1)
        except Exception as exc:
            row.update(status="INCOMPLETE", error=type(exc).__name__)
            exit_code = 2
        print(json.dumps(row, sort_keys=True))
    if checked == 0:
        print(json.dumps({"status": "INCOMPLETE", "error": "no eligible PoolTwap tokens", "block": block}))
        return 2
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
