"""Read-only PoolTwap guards shared by listing and monitoring (stdlib only)."""

def words(data):
    if not data.startswith("0x") or (len(data) - 2) % 64:
        raise ValueError("malformed ABI result")
    return [int(data[i:i + 64], 16) for i in range(2, len(data), 64)]


def settings(ch, registry, checker):
    # No guessed fallback: a pre-023 checker cannot certify the hardened policy.
    window = ch.u(registry, "twapWindow()")
    baseline = ch.u(checker, "baselineWindow()")
    floor = ch.u(checker, "minHarmonicLiquidity()")
    deviation = ch.u(checker, "maxTwapDeviationTicks()")
    if not (window > 0 and baseline > 0 and floor > 0 and deviation > 0):
        raise ValueError("invalid checker settings")
    return window, baseline, floor, deviation


def arrays(data):
    w = words(data)
    result = []
    for offset in w[:2]:
        if offset % 32 or offset // 32 >= len(w):
            raise ValueError("malformed observe offset")
        i = offset // 32
        if w[i] != 3 or len(w) < i + 4:
            raise ValueError("observe must return three observations")
        result.append(w[i + 1:i + 4])
    if len(result) != 2:
        raise ValueError("missing observe arrays")
    result[0] = [x - (1 << 256) if x >= 1 << 255 else x for x in result[0]]
    return result


def evaluate(window, baseline, floor, deviation, cardinality_next, ticks, spl):
    history = window + baseline
    errors = []
    if history + 1 > 65535:
        errors.append("UnsupportedHistory")
    if cardinality_next < history + 1:
        errors.append("RingTooSmall")
    dw = (spl[2] - spl[1]) % (1 << 160)
    dh = (spl[2] - spl[0]) % (1 << 160)
    if dw >= 1 << 128:
        errors.append("ZeroLiquidityInWindow")
    tick = (ticks[2] - ticks[1]) // window
    base_tick = (ticks[1] - ticks[0]) // baseline
    if abs(tick - base_tick) > deviation:
        errors.append("TwapDeviatesFromBaseline")
    h = (history << 128) // dh if dh else None
    w = (window << 128) // dw if dw else None
    if h is None or w is None:
        errors.append("InvalidLiquidityDelta")
    elif min(h, w) < floor:
        errors.append("LiquidityBelowFloor")
    return {"history": history, "required": history + 1, "cardinalityNext": cardinality_next,
            "historyLiquidity": h, "windowLiquidity": w, "tick": tick, "baselineTick": base_tick,
            "floor": floor, "nearFloor": h is not None and w is not None and min(h, w) <= 2 * floor,
            "errors": errors}


def inspect(ch, token, asset, pool, params):
    window, baseline, floor, deviation = params
    token_dec = ch.u(token, "decimals()")
    asset_dec = ch.u(asset, "decimals()")
    state = words(ch.call(pool, "slot0()"))
    ticks, spl = arrays(ch.call(pool, "observe(uint32[])", "[%d,%d,0]" % (window + baseline, window)))
    result = evaluate(window, baseline, floor, deviation, state[4], ticks, spl)
    if token_dec != 8 or asset_dec != 6:
        result["errors"].append("UnsupportedDecimals")
    result.update(token=token, pool=pool, cardinality=state[3], tokenDecimals=token_dec, assetDecimals=asset_dec)
    return result


def listing_check(ch, rep, registry, checker, token, asset, pool):
    try:
        params = settings(ch, registry, checker)
    except Exception:
        rep.fail("hardened checker settings", "legacy/pre-023 or unreadable checker: cannot certify readiness")
        return
    try:
        result = inspect(ch, token, asset, pool, params)
        rep.check(not result["errors"], "PoolTwap readiness", str(result))
        if result["nearFloor"]:
            rep.warn("harmonic liquidity within 2x floor", pool)
    except Exception as exc:
        rep.fail("PoolTwap readiness", "%s: history/settings unreadable (%s)" % (pool, type(exc).__name__))
