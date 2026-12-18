#!/usr/bin/env python3
"""Fixed-block Ethereum Mainnet + Nasdaq STRC stock-side alignment harness for sUSDat / STRCon.

Reads every ~1h (300-block fixed grid) from block 26,545,882 (2026-12-03T00:00:11Z)
through block 26,639,782 (2026-12-16T02:06:11Z) via Multicall3.aggregate3 on Ethereum Mainnet,
cross-verifying checkpoints across two independent public Ethereum archive RPC nodes
(eth.drpc.org + eth-mainnet.public.blastapi.io) using Python stdlib only.

Aligns:
  1. Saturn STRConPriceOracle (0x8201ff053Bb7C96c10Fb9611934C14142B2702dE):
     - primaryFeed: STRCon-USD (Calculated) (0xC353ac4b425f818Ad87E228bf816E15c2173AC07)
     - referenceFeed: STRCon / USD (Ondo API) (0x67d4Ae9f265270aE123c08D2657536771D19cD91)
     - syntheticSharesOracle.getSValue(STRCON) (0x9BC39DB6fbB44B91a48b8D5A6C208B82B1741bE6)
     - exact revert selector (FeedDeviation / StaleReferencePrice / etc.) and live deviationBps
       (100 bps until block 26,639,517, 300 bps from block 26,639,518 / 2026-12-16T01:13:23Z onward)
  2. Standalone Chainlink STRC / USD feed (0xf4d2076277fff631efc4385ab36b1f7734218d23)
  3. sUSDat.convertToAssets(1e18) and the active Morpho market oracles:
     - sUSDat / USDC (91.5% LLTV) 0x5228F1C53475EC7a7Be9099B5bC549268016461d
     - PT-sUSDat-14JAN2027 / USDC (91.5% LLTV) 0xf8D5E47A54DA277F3D6b8946D8D87969469CDC4D
     - sUSDat / USDT (86.0% LLTV) 0x8fFd2A88193849e3c88e10fF9274d881d89432D7
     - sUSDat / AUSD (86.0% LLTV) 0x78e16Ed8a8ebC86B707316dC84BA7e3E74A3b23A
  4. Secondary-market Curve sUSDat/USDC pool (0x04710a7b238386da58efad8b65e150e5e17aa522)
  5. Stock side: Nasdaq STRC strictly completed 5-minute bars (bar_end <= block.timestamp)
     including pre-market & after-hours (Yahoo Finance Chart API) + IPO-to-date STRC daily
     weekend/holiday close-to-reopen baseline (strc-closure-gaps.csv, strc-closure-summary.csv).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import csv
import datetime as dt
import json
import math
import statistics
import sys
import time
import urllib.error
import urllib.request
from decimal import Decimal, getcontext
from pathlib import Path

getcontext().prec = 50

ROOT_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT_DIR / "calibration"))
from gap_calibrator import keccak256_hex

NODE_A = "https://eth.drpc.org"
NODE_B = "https://eth-mainnet.public.blastapi.io"
NODE_C = "https://mainnet.gateway.tenderly.co"
MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11"

START_BLOCK = 26545882     # 2026-12-03T00:00:11Z
END_BLOCK = 26639782       # 2026-12-16T02:06:11Z
BLOCK_STEP = 300           # 314 fixed hourly grid points
DEV_UPDATE_BLOCK = 26639518  # 2026-12-16T01:13:23Z (deviationBps: 100 -> 300)

SUSDAT = "0xD166337499E176bbC38a1FBd113Ab144e5bd2Df7"
STRCON = "0xECABE1Ff8a9e1dC55899cf58dac8497ecE5Ae84c"
STRCON_ORACLE = "0x8201ff053Bb7C96c10Fb9611934C14142B2702dE"
PRIMARY_FEED = "0xC353ac4b425f818Ad87E228bf816E15c2173AC07"     # STRCon-USD (Calculated)
REFERENCE_FEED = "0x67d4Ae9f265270aE123c08D2657536771D19cD91"   # STRCon / USD (Ondo API)
SYNTH_SHARES = "0x9BC39DB6fbB44B91a48b8D5A6C208B82B1741bE6"     # Ondo SyntheticSharesOracle
CHAINLINK_STRC = "0xf4d2076277fff631efc4385ab36b1f7734218d23"   # STRC / USD
CURVE_SUSDAT_USDC = "0x04710a7b238386da58efad8b65e150e5e17aa522"
ORACLE_FEED_LABEL = f"sUSDat / STRConPriceOracle {STRCON_ORACLE}"

MORPHO_ORACLES = [
    ("susdat_usdc_915", "0x5228F1C53475EC7a7Be9099B5bC549268016461d"),
    ("pt_susdat_usdc_915", "0xf8D5E47A54DA277F3D6b8946D8D87969469CDC4D"),
    ("susdat_usdt_860", "0x8fFd2A88193849e3c88e10fF9274d881d89432D7"),
    ("susdat_ausd_860", "0x78e16Ed8a8ebC86B707316dC84BA7e3E74A3b23A"),
]

# Known custom error selectors from STRConPriceOracle
KNOWN_ERRORS = {
    keccak256_hex(sig)[:10]: sig.split("(")[0]
    for sig in [
        "FeedDeviation()",
        "StaleReferencePrice()",
        "InvalidOracleRound()",
        "AssetPaused()",
        "InvalidSValue()",
        "UnderlyingPriceOutOfBounds()",
    ]
}

SEL_GET_PRICE = keccak256_hex("getPrice()")[:10]
SEL_DEV_BPS = keccak256_hex("deviationBps()")[:10]
SEL_LRD = keccak256_hex("latestRoundData()")[:10]
SEL_GET_SVAL = keccak256_hex("getSValue(address)")[:10] + "000000000000000000000000" + STRCON[2:].lower()
SEL_CONV_ASSETS = keccak256_hex("convertToAssets(uint256)")[:10] + f"{10**18:064x}"
SEL_PRICE = keccak256_hex("price()")[:10]
SEL_CURVE_DY = keccak256_hex("get_dy(uint256,uint256,uint256)")[:10] + f"{1:064x}{0:064x}{10**18:064x}"
SEL_CURVE_PO = keccak256_hex("price_oracle()")[:10]
SEL_MC3_TS = keccak256_hex("getCurrentBlockTimestamp()")[:10]
SEL_AGG3 = keccak256_hex("aggregate3((address,bool,bytes)[])")[:10]


def fmt_num(val: float, decimals: int) -> str:
    s = f"{val:.{decimals}f}"
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    return "0" if s == "-0" else s


def quantile_sorted(xs: list[float], q: float) -> float:
    if len(xs) == 1:
        return xs[0]
    pos = (len(xs) - 1) * q
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return xs[lo]
    return xs[lo] + (xs[hi] - xs[lo]) * (pos - lo)


def rpc_call(url: str, method: str, params: list, retries: int = 5):
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for attempt in range(retries):
        req = urllib.request.Request(
            url,
            data=payload,
            headers={"Content-Type": "application/json", "User-Agent": "Mozilla/5.0"},
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                d = json.loads(resp.read().decode())
            if "error" in d:
                raise RuntimeError(f"RPC error from {url}: {d['error']}")
            return d["result"]
        except Exception:
            if attempt == retries - 1:
                raise
            time.sleep(1.0 * (attempt + 1))


def rpc_batch(url: str, calls: list[tuple[str, list]], chunk_size: int = 6, delay_s: float = 0.0) -> list:
    """Execute calls via bounded concurrent single JSON-RPC requests (works on nodes that reject JSON-RPC batch arrays)."""
    out = [None] * len(calls)

    def _one(idx_call):
        idx, (m, p) = idx_call
        if delay_s > 0:
            time.sleep(delay_s)
        return idx, rpc_call(url, m, p, retries=6)

    with concurrent.futures.ThreadPoolExecutor(max_workers=chunk_size) as ex:
        for idx, res in ex.map(_one, enumerate(calls)):
            out[idx] = res
    return out


def encode_aggregate3(specs: list[tuple[str, bool, str]]) -> str:
    """ABI-encode Multicall3.aggregate3((address target, bool allowFailure, bytes callData)[])."""
    n = len(specs)
    encoded_tuples: list[bytes] = []
    for target, allow_fail, hex_data in specs:
        raw_data = bytes.fromhex(hex_data[2:] if hex_data.startswith("0x") else hex_data)
        padded_len = ((len(raw_data) + 31) // 32) * 32
        t_bytes = (
            bytes.fromhex(target[2:].lower().rjust(64, "0"))
            + (1 if allow_fail else 0).to_bytes(32, "big")
            + (96).to_bytes(32, "big")
            + len(raw_data).to_bytes(32, "big")
            + raw_data.ljust(padded_len, b"\x00")
        )
        encoded_tuples.append(t_bytes)

    head_size = n * 32
    offsets = []
    cur = head_size
    for tb in encoded_tuples:
        offsets.append(cur.to_bytes(32, "big"))
        cur += len(tb)

    body = (
        (32).to_bytes(32, "big")
        + n.to_bytes(32, "big")
        + b"".join(offsets)
        + b"".join(encoded_tuples)
    )
    return SEL_AGG3 + body.hex()


def decode_aggregate3(hex_res: str) -> list[tuple[bool, bytes]]:
    raw = bytes.fromhex(hex_res[2:])
    arr_off = int.from_bytes(raw[0:32], "big")
    n = int.from_bytes(raw[arr_off : arr_off + 32], "big")
    base = arr_off + 32
    out: list[tuple[bool, bytes]] = []
    for i in range(n):
        t_off = base + int.from_bytes(raw[base + i * 32 : base + (i + 1) * 32], "big")
        success = int.from_bytes(raw[t_off : t_off + 32], "big") != 0
        d_off = t_off + int.from_bytes(raw[t_off + 32 : t_off + 64], "big")
        d_len = int.from_bytes(raw[d_off : d_off + 32], "big")
        data = raw[d_off + 32 : d_off + 32 + d_len]
        out.append((success, data))
    return out


def classify_us_session(ts: int) -> str:
    """Dec 2026 is EST (UTC-5):
      - weekend: Saturday or Sunday in EST
      - premarket: Mon-Fri 04:00..09:30 EST (09:00..14:30 UTC)
      - regular: Mon-Fri 09:30..16:00 EST (14:30..21:00 UTC)
      - afterhours: Mon-Fri 16:00..20:00 EST (21:00..01:00 UTC)
      - overnight: Mon-Fri 20:00..04:00 EST (01:00..09:00 UTC)
    """
    est = dt.datetime.fromtimestamp(ts - 5 * 3600, tz=dt.timezone.utc)
    wd = est.weekday()
    mins = est.hour * 60 + est.minute
    if wd >= 5:
        return "weekend"
    if 4 * 60 <= mins < 9 * 60 + 30:
        return "premarket"
    if 9 * 60 + 30 <= mins < 16 * 60:
        return "regular"
    if 16 * 60 <= mins < 20 * 60:
        return "afterhours"
    return "overnight"


def fetch_yahoo_strc_5m() -> list[dict]:
    url = "https://query1.finance.yahoo.com/v8/finance/chart/STRC?range=1mo&interval=5m&includePrePost=true"
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=20) as r:
        d = json.loads(r.read().decode())
    res = d["chart"]["result"][0]
    ts = res["timestamp"]
    q = res["indicators"]["quote"][0]
    bars = []
    for t, o, h, l, c, v in zip(ts, q["open"], q["high"], q["low"], q["close"], q["volume"]):
        if c is None:
            continue
        start_ts = int(t)
        end_ts = start_ts + 300
        bars.append({
            "start_ts": start_ts,
            "end_ts": end_ts,
            "utc": dt.datetime.fromtimestamp(end_ts, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "open": float(o) if o is not None else float(c),
            "high": float(h) if h is not None else float(c),
            "low": float(l) if l is not None else float(c),
            "close": float(c),
            "volume": float(v or 0.0),
        })
    return bars


def fetch_yahoo_strc_daily_closures(max_date: str | None = "2026-12-16") -> dict:
    url = "https://query1.finance.yahoo.com/v8/finance/chart/STRC?range=2y&interval=1d"
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=20) as r:
        d = json.loads(r.read().decode())
    res = d["chart"]["result"][0]
    ts = res["timestamp"]
    q = res["indicators"]["quote"][0]
    days = []
    for t, o, c in zip(ts, q["open"], q["close"]):
        if o is None or c is None or o <= 0 or c <= 0:
            continue
        day = dt.datetime.fromtimestamp(t, tz=dt.timezone.utc).strftime("%Y-%m-%d")
        if max_date and day > max_date:
            continue
        days.append((day, float(o), float(c)))
    closures = []
    for i in range(1, len(days)):
        d0, _, c0 = days[i - 1]
        d1, o1, _ = days[i]
        cdays = (dt.date.fromisoformat(d1) - dt.date.fromisoformat(d0)).days
        if cdays >= 2:
            gap_pct = (o1 / c0 - 1.0) * 100.0
            log_gap_pct = math.log(o1 / c0) * 100.0
            closures.append({
                "close_date": d0,
                "reopen_date": d1,
                "closed_days": cdays,
                "close_usd": c0,
                "reopen_open_usd": o1,
                "gap_pct": gap_pct,
                "log_gap_pct": log_gap_pct,
            })
    gaps = [x["gap_pct"] for x in closures]
    lgaps = [x["log_gap_pct"] for x in closures]
    sg = sorted(gaps)
    return {
        "first_day": days[0][0],
        "last_day": days[-1][0],
        "trading_days": len(days),
        "closures_count": len(closures),
        "gap_min_pct": sg[0],
        "gap_p05_pct": quantile_sorted(sg, 0.05),
        "gap_median_pct": quantile_sorted(sg, 0.50),
        "gap_p95_pct": quantile_sorted(sg, 0.95),
        "gap_max_pct": sg[-1],
        "gap_std_pct": statistics.stdev(gaps),
        "log_gap_std_pct": statistics.stdev(lgaps),
        "closures_beyond_100bps": sum(1 for g in gaps if abs(g) > 1.0),
        "closures_beyond_300bps": sum(1 for g in gaps if abs(g) > 3.0),
        "closures_beyond_420bps": sum(1 for g in gaps if abs(g) > 4.2),
        "recent_closures": closures[-6:],
        "all_closures": closures,
    }


def decode_error_name(data: bytes) -> str:
    if not data:
        return "REVERT_EMPTY"
    sel = "0x" + data[:4].hex()
    return KNOWN_ERRORS.get(sel, f"REVERT_{sel}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out-dir", type=Path, default=Path("out/rwa-oracle-gaps"))
    parser.add_argument("--rpc-cache", type=Path, default=None)
    parser.add_argument("--summary-out", type=Path, default=None)
    parser.add_argument("--max-daily-date", type=str, default="2026-12-16")
    parser.add_argument("--refresh-rpc", action="store_true")
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    call_specs = [
        (MULTICALL3, False, SEL_MC3_TS),                # 0: block.timestamp
        (STRCON_ORACLE, True, SEL_GET_PRICE),           # 1: STRConPriceOracle.getPrice()
        (STRCON_ORACLE, True, SEL_DEV_BPS),             # 2: STRConPriceOracle.deviationBps()
        (PRIMARY_FEED, True, SEL_LRD),                  # 3: STRCon-USD (Calculated)
        (REFERENCE_FEED, True, SEL_LRD),                # 4: STRCon / USD (Ondo API)
        (SYNTH_SHARES, True, SEL_GET_SVAL),             # 5: SyntheticSharesOracle.getSValue(STRCON)
        (CHAINLINK_STRC, True, SEL_LRD),                # 6: Chainlink STRC / USD
        (SUSDAT, True, SEL_CONV_ASSETS),                # 7: sUSDat.convertToAssets(1e18)
        (MORPHO_ORACLES[0][1], True, SEL_PRICE),        # 8: sUSDat/USDC 91.5%
        (MORPHO_ORACLES[1][1], True, SEL_PRICE),        # 9: PT-sUSDat/USDC 91.5%
        (MORPHO_ORACLES[2][1], True, SEL_PRICE),        # 10: sUSDat/USDT 86.0%
        (MORPHO_ORACLES[3][1], True, SEL_PRICE),        # 11: sUSDat/AUSD 86.0%
        (CURVE_SUSDAT_USDC, True, SEL_CURVE_DY),        # 12: Curve get_dy(1, 0, 1e18)
        (CURVE_SUSDAT_USDC, True, SEL_CURVE_PO),        # 13: Curve price_oracle()
    ]
    mc_calldata = encode_aggregate3(call_specs)

    if args.rpc_cache is not None and args.rpc_cache.exists() and not args.refresh_rpc:
        cached_rpc = json.loads(args.rpc_cache.read_text(encoding="utf-8"))
        blocks = cached_rpc["blocks"]
        results_a = cached_rpc["results_a"]
        cp_indices = cached_rpc["cp_indices"]
        mismatches = cached_rpc["mismatches"]
        node_b_used = cached_rpc["node_b_used"]
        assert blocks[0] == START_BLOCK and blocks[-1] == END_BLOCK and len(blocks) == 314
        print(f"Loaded cached RPC grid ({len(blocks)} blocks) from {args.rpc_cache}", flush=True)
    else:
        blocks = list(range(START_BLOCK, END_BLOCK + 1, BLOCK_STEP))
        assert len(blocks) == 314
        print(f"Grid: {len(blocks)} blocks from {blocks[0]} to {blocks[-1]} (step={BLOCK_STEP})", flush=True)

        calls_a = [("eth_call", [{"to": MULTICALL3, "data": mc_calldata}, hex(b)]) for b in blocks]
        print(f"Fetching {len(calls_a)} blocks from NODE_A ({NODE_A})...", flush=True)
        results_a = rpc_batch(NODE_A, calls_a, chunk_size=6, delay_s=0.02)

        cp_indices = sorted({int(round(i * (len(blocks) - 1) / 24)) for i in range(25)})
        calls_b = [("eth_call", [{"to": MULTICALL3, "data": mc_calldata}, hex(blocks[idx])]) for idx in cp_indices]
        node_b_used = NODE_B
        try:
            print(f"Cross-verifying {len(cp_indices)} checkpoints on NODE_B ({NODE_B})...", flush=True)
            results_b = rpc_batch(NODE_B, calls_b, chunk_size=4, delay_s=0.05)
        except Exception as e:
            print(f"NODE_B failed ({e}), falling back to NODE_C ({NODE_C})...", flush=True)
            node_b_used = NODE_C
            results_b = rpc_batch(NODE_C, calls_b, chunk_size=2, delay_s=0.15)

        mismatches = 0
        for idx, res_b in zip(cp_indices, results_b):
            if results_a[idx] != res_b:
                mismatches += 1
                print(f"  MISMATCH at block {blocks[idx]}!")
        print(f"Node cross-verification: {len(cp_indices) - mismatches}/{len(cp_indices)} byte-identical (mismatches={mismatches})", flush=True)
        assert mismatches == 0, f"Cross-node mismatches: {mismatches}"

        if args.rpc_cache is not None:
            args.rpc_cache.parent.mkdir(parents=True, exist_ok=True)
            args.rpc_cache.write_text(
                json.dumps({
                    "blocks": blocks,
                    "results_a": results_a,
                    "cp_indices": cp_indices,
                    "mismatches": mismatches,
                    "node_b_used": node_b_used,
                }),
                encoding="utf-8",
            )

    print("Fetching Nasdaq STRC 5-minute (incl. pre/post) and daily history from Yahoo Finance...", flush=True)
    strc_bars = fetch_yahoo_strc_5m()
    strc_daily = fetch_yahoo_strc_daily_closures(max_date=args.max_daily_date or None)

    def match_strc_bar(ts: int) -> tuple[dict | None, int | None]:
        best = None
        for b in strc_bars:
            if b["end_ts"] <= ts:
                best = b
            else:
                break
        if best is None:
            return None, None
        return best, ts - best["end_ts"]

    rows = []
    last_live_oracle_dec: Decimal | None = None

    for blk, hex_res in zip(blocks, results_a):
        items = decode_aggregate3(hex_res)
        ts = int.from_bytes(items[0][1], "big")
        utc_str = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        session = classify_us_session(ts)
        market_open = (session == "regular")

        ora_ok, ora_data = items[1]
        ora_err = "" if ora_ok else decode_error_name(ora_data)

        dev_bps_limit = int.from_bytes(items[2][1], "big") if items[2][0] and len(items[2][1]) == 32 else None
        assert dev_bps_limit is not None

        p_raw = items[3][1]
        p_int = int.from_bytes(p_raw[32:64], "big", signed=True)
        p_px = p_int / 1e8
        p_upd = int.from_bytes(p_raw[96:128], "big")
        p_age = max(0, ts - p_upd)

        r_raw = items[4][1]
        r_int = int.from_bytes(r_raw[32:64], "big", signed=True)
        r_px = r_int / 1e8
        r_upd = int.from_bytes(r_raw[96:128], "big")
        r_age = max(0, ts - r_upd)

        sv_raw = items[5][1]
        s_val = int.from_bytes(sv_raw[0:32], "big") / 1e18

        cl_raw = items[6][1]
        cl_strc_px = int.from_bytes(cl_raw[32:64], "big", signed=True) / 1e8
        cl_strc_upd = int.from_bytes(cl_raw[96:128], "big")
        cl_strc_age = max(0, ts - cl_strc_upd)

        conv_ok = items[7][0]
        oracle_dec = (
            Decimal(int.from_bytes(items[7][1], "big")) / Decimal(10**6)
            if conv_ok and len(items[7][1]) == 32
            else None
        )
        assert conv_ok == ora_ok
        if oracle_dec is not None:
            last_live_oracle_dec = oracle_dec
        assert last_live_oracle_dec is not None

        m_oks = [items[8][0], items[9][0], items[10][0], items[11][0]]
        assert all(m == ora_ok for m in m_oks), f"Morpho oracle divergence at block {blk}: {m_oks} vs {ora_ok}"

        assert items[12][0] and len(items[12][1]) == 32
        token_dec = Decimal(int.from_bytes(items[12][1], "big")) / Decimal(10**6)
        assert items[13][0] and len(items[13][1]) == 32
        curve_ema_dec = Decimal(int.from_bytes(items[13][1], "big")) / Decimal(10**18)

        gap_pct = (
            float((token_dec / oracle_dec - Decimal(1)) * Decimal(100))
            if oracle_dec is not None
            else None
        )
        gap_vs_last_pct = float((token_dec / last_live_oracle_dec - Decimal(1)) * Decimal(100))

        oracle_frozen = (not market_open) and (p_age >= 7200)

        diff_int = abs(p_int - r_int)
        dev_bps_ceil = (diff_int * 10000 + p_int - 1) // p_int
        assert (dev_bps_ceil > dev_bps_limit) == (not ora_ok), f"Parity failure at {blk}"
        signed_ref_vs_prim_pct = (r_px / p_px - 1.0) * 100.0

        prim_implied_strc = p_px / s_val
        ref_implied_strc = r_px / s_val

        bar, bar_age = match_strc_bar(ts)
        yf_strc_close = bar["close"] if bar else None
        yf_bar_utc = bar["utc"] if bar else ""
        yf_vs_prim_pct = ((yf_strc_close / prim_implied_strc - 1.0) * 100.0) if yf_strc_close else None
        yf_vs_ref_pct = ((yf_strc_close / ref_implied_strc - 1.0) * 100.0) if yf_strc_close else None

        rows.append({
            "chain": "ethereum",
            "asset": "sUSDat",
            "reading_utc": utc_str,
            "token_price_usd": fmt_num(float(token_dec), 6),
            "oracle_usd": fmt_num(float(oracle_dec), 6) if oracle_dec is not None else "",
            "oracle_feed": ORACLE_FEED_LABEL,
            "gap_pct": fmt_num(gap_pct, 4) if gap_pct is not None else "",
            "oracle_age_s": str(p_age),
            "oracle_frozen": "true" if oracle_frozen else "false",
            "market_open": "true" if market_open else "false",
            "block": str(blk),
            "us_session": session,
            "strcon_oracle_ok": "true" if ora_ok else "false",
            "strcon_oracle_err": ora_err,
            "morpho_oracles_ok": "true" if all(m_oks) else "false",
            "last_live_oracle_usd": fmt_num(float(last_live_oracle_dec), 6),
            "gap_vs_last_oracle_pct": fmt_num(gap_vs_last_pct, 4),
            "curve_ema_usd": fmt_num(float(curve_ema_dec), 6),
            "deviation_bps_limit": str(dev_bps_limit),
            "feed_dev_bps_ceil": str(dev_bps_ceil),
            "primary_calc_usd": fmt_num(p_px, 6),
            "reference_api_usd": fmt_num(r_px, 6),
            "reference_age_s": str(r_age),
            "ref_vs_prim_pct": fmt_num(signed_ref_vs_prim_pct, 4),
            "s_value": fmt_num(s_val, 8),
            "prim_implied_strc_usd": fmt_num(prim_implied_strc, 4),
            "ref_implied_strc_usd": fmt_num(ref_implied_strc, 4),
            "chainlink_strc_usd": fmt_num(cl_strc_px, 4),
            "chainlink_strc_age_s": str(cl_strc_age),
            "nasdaq_strc_bar_utc": yf_bar_utc,
            "nasdaq_strc_bar_age_s": str(bar_age) if bar_age is not None else "",
            "nasdaq_strc_close_usd": fmt_num(yf_strc_close, 4) if yf_strc_close is not None else "",
            "nasdaq_vs_prim_pct": fmt_num(yf_vs_prim_pct, 4) if yf_vs_prim_pct is not None else "",
            "nasdaq_vs_ref_pct": fmt_num(yf_vs_ref_pct, 4) if yf_vs_ref_pct is not None else "",
        })

    hourly_csv = args.out_dir / "susdat-strc-hourly.csv"
    with hourly_csv.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()), lineterminator="\n")
        w.writeheader()
        w.writerows(rows)

    gaps_csv = args.out_dir / "strc-closure-gaps.csv"
    with gaps_csv.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "asset", "close_date", "reopen_date", "closed_days",
            "close_usd", "reopen_open_usd", "gap_pct", "log_gap_pct",
        ])
        for c in strc_daily["all_closures"]:
            w.writerow([
                "STRC",
                c["close_date"],
                c["reopen_date"],
                str(c["closed_days"]),
                fmt_num(c["close_usd"], 4),
                fmt_num(c["reopen_open_usd"], 4),
                fmt_num(c["gap_pct"], 4),
                fmt_num(c["log_gap_pct"], 4),
            ])

    summary_csv = args.out_dir / "strc-closure-summary.csv"
    with summary_csv.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "asset", "closures", "gap_min_pct", "gap_p05_pct", "gap_median_pct",
            "gap_p95_pct", "gap_max_pct", "gap_std_pct", "log_gap_std_pct",
            "closures_beyond_100bps", "closures_beyond_300bps", "closures_beyond_420bps",
        ])
        w.writerow([
            "STRC",
            str(strc_daily["closures_count"]),
            fmt_num(strc_daily["gap_min_pct"], 4),
            fmt_num(strc_daily["gap_p05_pct"], 4),
            fmt_num(strc_daily["gap_median_pct"], 4),
            fmt_num(strc_daily["gap_p95_pct"], 4),
            fmt_num(strc_daily["gap_max_pct"], 4),
            fmt_num(strc_daily["gap_std_pct"], 4),
            fmt_num(strc_daily["log_gap_std_pct"], 4),
            str(strc_daily["closures_beyond_100bps"]),
            str(strc_daily["closures_beyond_300bps"]),
            str(strc_daily["closures_beyond_420bps"]),
        ])

    reverts_all = [r for r in rows if r["strcon_oracle_ok"] == "false"]
    reverts_272 = [r for r in rows[:272] if r["strcon_oracle_ok"] == "false"]
    summary = {
        "hourly_rows": len(rows),
        "start_block": blocks[0],
        "start_utc": rows[0]["reading_utc"],
        "end_block": blocks[-1],
        "end_utc": rows[-1]["reading_utc"],
        "slice_272_end_utc": rows[271]["reading_utc"],
        "slice_272_reverts": len(reverts_272),
        "full_window_reverts": len(reverts_all),
        "regular_session_reverts": sum(1 for r in reverts_all if r["market_open"] == "true"),
        "counterfactual_gt_300bps_all": sum(1 for r in rows if int(r["feed_dev_bps_ceil"]) > 300),
        "strc_closures_count": strc_daily["closures_count"],
        "strc_first_day": strc_daily["first_day"],
        "strc_last_day": strc_daily["last_day"],
        "strc_log_gap_std_pct": round(strc_daily["log_gap_std_pct"], 4),
        "strc_beyond_100bps": strc_daily["closures_beyond_100bps"],
        "strc_beyond_300bps": strc_daily["closures_beyond_300bps"],
        "strc_beyond_420bps": strc_daily["closures_beyond_420bps"],
    }
    if args.summary_out is not None:
        args.summary_out.parent.mkdir(parents=True, exist_ok=True)
        args.summary_out.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
