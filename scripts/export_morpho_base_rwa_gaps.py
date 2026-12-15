#!/usr/bin/env python3
"""Export Base Mainnet (8453) Coinbase B20 tokenized-stock vs Chainlink NAV gaps
and 1-year (55-closure) NYSE/Nasdaq close-to-reopen baseline gaps for
matsblocknode1957-oss/morpho-liquidation-records (data/rwa-oracle-gaps/).

Uses Multicall3 on a fixed 15-minute (4,500-block) Base archive grid
[69045126, 70656126] and cross-verifies checkpoints across two independent Base
archive RPC endpoints using Python stdlib only.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import math
import statistics
import time
import urllib.error
import urllib.request
from decimal import Decimal, getcontext
from pathlib import Path

getcontext().prec = 50

NODE_A = "https://base-rpc.publicnode.com"
NODE_B = "https://base.gateway.tenderly.co"
MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11"

START_BLOCK = 69045126
END_BLOCK = 70656126
BLOCK_STEP_15M = 4500
GRID_POINTS = 359
START_TS = 1796999400  # 2026-12-11T14:30:00Z
END_TS = 1797321600    # 2026-12-15T08:00:00Z

Q192 = Decimal(1 << 192)
DEC_ADJ = Decimal(100)  # token0 = 6-dec USDC, token1 = 8-dec B20 stock -> 10^(8-6) = 100

ASSETS = [
    {
        "asset": "NVDAc",
        "token": "0xb20000000000000000000078ee7ce2fe4908108c",
        "pool": "0x60661b315553eb81872deea9a66d567cf0ccd33b",
        "fee_tier": "0.30%",
        "feed": "0x04689a41629776563E6822F76f2e57D148d28513",
        "oracle_feed": "NVDAc / USD 0x04689a41629776563E6822F76f2e57D148d28513",
    },
    {
        "asset": "AAPLc",
        "token": "0xb200000000000000000000c2e324d24d7eecd1fb",
        "pool": "0x97f35d1e92795327614be000cd18cba1be2c1931",
        "fee_tier": "0.30%",
        "feed": "0x787f13dEa48Db0897CbCDD985de77809D837F988",
        "oracle_feed": "AAPLc / USD 0x787f13dEa48Db0897CbCDD985de77809D837F988",
    },
    {
        "asset": "MSFTc",
        "token": "0xb200000000000000000000ab99cfa739e253872b",
        "pool": "0xd73cbecc0f62c7c1704332ed119514d6d84dc607",
        "fee_tier": "1.00%",
        "feed": "0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c",
        "oracle_feed": "MSFTc / USD 0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c",
    },
    {
        "asset": "GOOGLc",
        "token": "0xb2000000000000000000002d0ba3164cc74f58b7",
        "pool": "0x1f52f46bac657564c31122b12b43a459e09273c8",
        "fee_tier": "1.00%",
        "feed": "0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2",
        "oracle_feed": "GOOGLc / USD 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2",
    },
]

NYSE_TICKERS = [
    "AAPL", "AMD", "AVGO", "COIN", "CRWV", "GOOGL", "HIMS",
    "INTC", "MSFT", "MSTR", "NBIS", "NVDA", "SMCI", "TSLA",
]


def fmt_utc(ts: int) -> str:
    return dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def fmt_day(ts: int) -> str:
    return dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc).strftime("%Y-%m-%d")


def is_nyse_open_est(ts: int) -> bool:
    """Dec 2026 is EST (UTC-5): regular session is Mon-Fri 14:30:00..20:59:59 UTC."""
    d = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc)
    if d.weekday() >= 5:
        return False
    mins = d.hour * 60 + d.minute
    return 14 * 60 + 30 <= mins < 21 * 60


def rpc_call(url: str, method: str, params: list, retries: int = 6):
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for attempt in range(retries):
        req = urllib.request.Request(
            url,
            data=payload,
            headers={"Content-Type": "application/json", "User-Agent": "morpho-rwa-gap-exporter/1.0"},
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                data = json.loads(resp.read().decode())
            if "error" in data:
                raise RuntimeError(f"RPC error from {url} ({method}): {data['error']}")
            return data["result"]
        except (urllib.error.URLError, RuntimeError, TimeoutError):
            if attempt == retries - 1:
                raise
            time.sleep(1.2 * (attempt + 1))


def rpc_batch(url: str, calls: list[tuple[str, list]], chunk_size: int = 30, delay_s: float = 0.0) -> list:
    out = [None] * len(calls)
    for start in range(0, len(calls), chunk_size):
        if start > 0 and delay_s > 0:
            time.sleep(delay_s)
        chunk = calls[start : start + chunk_size]
        payload = json.dumps(
            [{"jsonrpc": "2.0", "id": i, "method": m, "params": p} for i, (m, p) in enumerate(chunk)]
        ).encode()
        for attempt in range(6):
            req = urllib.request.Request(
                url,
                data=payload,
                headers={"Content-Type": "application/json", "User-Agent": "morpho-rwa-gap-exporter/1.0"},
            )
            try:
                with urllib.request.urlopen(req, timeout=25) as resp:
                    res = json.loads(resp.read().decode())
                for item in res:
                    if "error" in item:
                        raise RuntimeError(f"Batch RPC error from {url}: {item['error']}")
                    out[start + item["id"]] = item["result"]
                break
            except (urllib.error.URLError, RuntimeError, TimeoutError):
                if attempt == 5:
                    raise
                time.sleep(1.2 * (attempt + 1))
    return out


def encode_multicall3_aggregate(subcalls: list[tuple[str, str]]) -> str:
    """Encode Multicall3.aggregate((address target, bytes callData)[]) -> selector 0x252dba42.
    Each subcall has a fixed 4-byte selector, so each tuple occupies exactly 0x80 (128) bytes.
    """
    n = len(subcalls)
    parts = [
        "252dba42",
        f"{0x20:064x}",
        f"{n:064x}",
    ]
    # Head offsets relative to start of tuple array elements (after length word)
    # Array heads take n * 0x20 bytes; tuple i starts at n * 0x20 + i * 0x80
    for i in range(n):
        parts.append(f"{n * 0x20 + i * 0x80:064x}")
    for target, sel_hex in subcalls:
        addr_clean = target.lower().removeprefix("0x").rjust(64, "0")
        sel_clean = sel_hex.lower().removeprefix("0x").ljust(64, "0")
        parts.append(addr_clean)
        parts.append(f"{0x40:064x}")  # offset to bytes within tuple
        parts.append(f"{4:064x}")     # bytes length = 4
        parts.append(sel_clean)
    return "0x" + "".join(parts)


def decode_multicall3_aggregate(hex_result: str) -> tuple[int, list[bytes]]:
    raw = bytes.fromhex(hex_result.removeprefix("0x"))
    block_num = int.from_bytes(raw[0:32], "big")
    arr_offset = int.from_bytes(raw[32:64], "big")
    n = int.from_bytes(raw[arr_offset : arr_offset + 32], "big")
    items_base = arr_offset + 32
    items: list[bytes] = []
    for i in range(n):
        item_rel = int.from_bytes(raw[items_base + i * 32 : items_base + (i + 1) * 32], "big")
        item_pos = items_base + item_rel
        length = int.from_bytes(raw[item_pos : item_pos + 32], "big")
        items.append(raw[item_pos + 32 : item_pos + 32 + length])
    return block_num, items


def sqrt_price_to_usd(sqrt_p: int) -> Decimal:
    sp = Decimal(sqrt_p)
    return (DEC_ADJ * Q192) / (sp * sp)


def quantile_sorted(xs: list[float], q: float) -> float:
    if len(xs) == 1:
        return xs[0]
    pos = (len(xs) - 1) * q
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return xs[lo]
    return xs[lo] + (xs[hi] - xs[lo]) * (pos - lo)


def fmt_num(val: float, decimals: int) -> str:
    s = f"{val:.{decimals}f}"
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    return "0" if s == "-0" else s


def collect_base_b20(out_dir: Path) -> dict:
    subcalls: list[tuple[str, str]] = [(MULTICALL3, "0x0f28c97d")]  # getCurrentBlockTimestamp()
    for a in ASSETS:
        subcalls.append((a["pool"], "0x3850c7bd"))  # slot0()
    for a in ASSETS:
        subcalls.append((a["feed"], "0xfeaf968c"))  # latestRoundData()

    calldata = encode_multicall3_aggregate(subcalls)
    grid_blocks = [START_BLOCK + k * BLOCK_STEP_15M for k in range(GRID_POINTS)]
    assert grid_blocks[-1] == END_BLOCK

    print(f"Querying {GRID_POINTS} Base archive blocks [{START_BLOCK}..{END_BLOCK}] via Multicall3 on Node A...")
    node_a_calls = [("eth_call", [{"to": MULTICALL3, "data": calldata}, hex(bn)]) for bn in grid_blocks]
    res_a = rpc_batch(NODE_A, node_a_calls, chunk_size=30, delay_s=0.1)

    # Cross-verify 25 evenly spaced checkpoints (including endpoints) on Node B using single non-batched calls
    cp_indices = sorted(set(list(range(0, GRID_POINTS, 15)) + [GRID_POINTS - 1]))
    print(f"Cross-verifying {len(cp_indices)} archive checkpoints on Node B ({NODE_B})...")
    for idx_i, k in enumerate(cp_indices):
        if idx_i > 0:
            time.sleep(0.35)
        bn = grid_blocks[k]
        res_b_hex = rpc_call(NODE_B, "eth_call", [{"to": MULTICALL3, "data": calldata}, hex(bn)])
        assert res_b_hex == res_a[k], f"Node A vs Node B mismatch at block {bn} (k={k})"
    print(f"All {len(cp_indices)} Node B checkpoints matched Node A byte-for-byte!")

    # Decode and verify every timestamp == START_TS + k * 900
    readings_rows: list[list[str]] = []
    daily_buckets: dict[tuple[str, str], list[dict]] = {}
    per_asset_series: dict[str, list[tuple[int, Decimal, Decimal, int]]] = {a["asset"]: [] for a in ASSETS}

    for k, hex_res in enumerate(res_a):
        bn_ret, items = decode_multicall3_aggregate(hex_res)
        expected_bn = grid_blocks[k]
        expected_ts = START_TS + k * 900
        assert bn_ret == expected_bn, f"block number mismatch: {bn_ret} != {expected_bn}"
        evm_ts = int.from_bytes(items[0][0:32], "big")
        assert evm_ts == expected_ts, f"timestamp mismatch at block {expected_bn}: {evm_ts} != {expected_ts}"

        for i, a in enumerate(ASSETS):
            slot0_bytes = items[1 + i]
            sqrt_p = int.from_bytes(slot0_bytes[0:32], "big")
            token_dec = sqrt_price_to_usd(sqrt_p)

            lrd_bytes = items[5 + i]
            ans_raw = int.from_bytes(lrd_bytes[32:64], "big", signed=True)
            upd_ts = int.from_bytes(lrd_bytes[96:128], "big")
            oracle_dec = Decimal(ans_raw) / Decimal(10**8)
            per_asset_series[a["asset"]].append((expected_ts, token_dec, oracle_dec, upd_ts))

    for a in ASSETS:
        sym = a["asset"]
        feed_label = a["oracle_feed"]
        consec_unchanged_closed = 0
        prev_oracle_dec = None

        for ts, token_dec, oracle_dec, upd_ts in per_asset_series[sym]:
            gap_pct = float((token_dec / oracle_dec - Decimal(1)) * Decimal(100))
            age_s = max(0, ts - upd_ts)
            mkt_open = is_nyse_open_est(ts)

            if not mkt_open and prev_oracle_dec is not None and oracle_dec == prev_oracle_dec:
                consec_unchanged_closed += 1
            elif not mkt_open:
                consec_unchanged_closed = 1
            else:
                consec_unchanged_closed = 0
            prev_oracle_dec = oracle_dec

            oracle_frozen = (not mkt_open) and (consec_unchanged_closed >= 8)

            readings_rows.append([
                "base",
                sym,
                fmt_utc(ts),
                fmt_num(float(token_dec), 8),
                fmt_num(float(oracle_dec), 8),
                feed_label,
                fmt_num(gap_pct, 4),
                str(age_s),
                "true" if oracle_frozen else "false",
                "true" if mkt_open else "false",
            ])

            day = fmt_day(ts)
            daily_buckets.setdefault((sym, day), []).append({
                "gap": gap_pct,
                "age": age_s,
                "closed": not mkt_open,
                "frozen": oracle_frozen,
            })

    with (out_dir / "base-readings.csv").open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "chain", "asset", "reading_utc", "token_price_usd", "oracle_usd",
            "oracle_feed", "gap_pct", "oracle_age_s", "oracle_frozen", "market_open",
        ])
        w.writerows(readings_rows)

    daily_rows: list[list[str]] = []
    for a in ASSETS:
        sym = a["asset"]
        feed_label = a["oracle_feed"]
        for day in sorted(d for (s, d) in daily_buckets if s == sym):
            items = daily_buckets[(sym, day)]
            gaps = sorted(x["gap"] for x in items)
            daily_rows.append([
                "base",
                sym,
                feed_label,
                day,
                str(len(items)),
                fmt_num(gaps[0], 4),
                fmt_num(quantile_sorted(gaps, 0.05), 4),
                fmt_num(quantile_sorted(gaps, 0.50), 4),
                fmt_num(quantile_sorted(gaps, 0.95), 4),
                fmt_num(gaps[-1], 4),
                str(sum(1 for g in gaps if g < -1.0)),
                str(sum(1 for g in gaps if g > 1.0)),
                str(sum(1 for x in items if x["closed"])),
                str(max(x["age"] for x in items)),
                str(sum(1 for x in items if x["frozen"])),
            ])

    with (out_dir / "base-daily.csv").open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "chain", "asset", "oracle_feed", "day_utc", "readings",
            "gap_min_pct", "gap_p05_pct", "gap_median_pct", "gap_p95_pct", "gap_max_pct",
            "readings_below_100bps", "readings_above_100bps", "readings_market_closed",
            "oracle_age_max_s", "readings_oracle_frozen",
        ])
        w.writerows(daily_rows)

    return {
        "start_block": START_BLOCK,
        "start_utc": fmt_utc(START_TS),
        "end_block": END_BLOCK,
        "end_utc": fmt_utc(END_TS),
        "grid_points_per_asset": GRID_POINTS,
        "node_b_checkpoints_verified": len(cp_indices),
        "readings_count": len(readings_rows),
        "daily_count": len(daily_rows),
    }


def collect_nyse_closures(ohlcv_path: Path, out_dir: Path) -> dict:
    raw = json.loads(ohlcv_path.read_text(encoding="utf-8"))
    gap_rows: list[list[str]] = []
    summary_rows: list[list[str]] = []

    for sym in NYSE_TICKERS:
        series = raw[sym]
        dates = sorted(series.keys())
        asset_gaps: list[float] = []
        asset_log_gaps: list[float] = []
        for i in range(1, len(dates)):
            d0, d1 = dates[i - 1], dates[i]
            cdays = (dt.date.fromisoformat(d1) - dt.date.fromisoformat(d0)).days
            if cdays >= 2:
                c_px = float(series[d0]["close"])
                o_px = float(series[d1]["open"])
                gap_pct = (o_px / c_px - 1.0) * 100.0
                log_gap_pct = math.log(o_px / c_px) * 100.0
                asset_gaps.append(gap_pct)
                asset_log_gaps.append(log_gap_pct)
                gap_rows.append([
                    sym,
                    d0,
                    d1,
                    str(cdays),
                    fmt_num(c_px, 4),
                    fmt_num(o_px, 4),
                    fmt_num(gap_pct, 4),
                    fmt_num(log_gap_pct, 4),
                ])

        sg = sorted(asset_gaps)
        summary_rows.append([
            sym,
            str(len(sg)),
            fmt_num(sg[0], 4),
            fmt_num(quantile_sorted(sg, 0.05), 4),
            fmt_num(quantile_sorted(sg, 0.50), 4),
            fmt_num(quantile_sorted(sg, 0.95), 4),
            fmt_num(sg[-1], 4),
            fmt_num(statistics.stdev(asset_gaps), 4),
            fmt_num(statistics.stdev(asset_log_gaps), 4),
            str(sum(1 for g in asset_gaps if abs(g) > 1.0)),
            str(sum(1 for g in asset_gaps if abs(g) > 4.2)),
        ])

    with (out_dir / "nyse-closure-gaps.csv").open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "asset", "close_date", "reopen_date", "closed_days",
            "close_usd", "reopen_open_usd", "gap_pct", "log_gap_pct",
        ])
        w.writerows(gap_rows)

    with (out_dir / "nyse-closure-summary.csv").open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow([
            "asset", "closures", "gap_min_pct", "gap_p05_pct", "gap_median_pct",
            "gap_p95_pct", "gap_max_pct", "gap_std_pct", "log_gap_std_pct",
            "closures_beyond_100bps", "closures_beyond_420bps",
        ])
        w.writerows(summary_rows)

    return {
        "tickers": len(NYSE_TICKERS),
        "closure_rows": len(gap_rows),
        "summary_rows": len(summary_rows),
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path("/Users/wangtangjie/Projects/morpho-liquidation-records/data/rwa-oracle-gaps"),
    )
    parser.add_argument(
        "--ohlcv",
        type=Path,
        default=Path("/Users/wangtangjie/.gemini/antigravity/brain/e9d09e24-38e2-4003-acc1-308b08c6f534/scratch/base_b20_1y_ohlcv.json"),
    )
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    base_meta = collect_base_b20(args.out_dir)
    nyse_meta = collect_nyse_closures(args.ohlcv, args.out_dir)
    print(json.dumps({"base": base_meta, "nyse": nyse_meta}, indent=2))


if __name__ == "__main__":
    main()
