#!/usr/bin/env python3
"""Build a local sample "old volume": a per-station WAL with N versions,
one middle record carrying corrupted payload bytes.

The damage model matches the in-scope incident: the record header
(magic/version/ts/length) and the declared length stay intact and the
whole record is present, but the payload no longer matches its CRC.
Records before and after the corrupt one are fully valid.

Usage:
    python3 scripts/make_damaged_wal.py --data-dir DIR --station st-1 \
        --versions 5 [--corrupt-version 3] [--points 6]

Writes DIR/wal/<station>.wal and, when --json-dir is given, one
<station>-v<N>.json payload file per version (so the demo can post a
new curve using the same shape).
"""
from __future__ import annotations

import argparse
import json
import os
import sys

# Make ``app`` importable regardless of the current working directory;
# run with -I so the data directory itself is never on sys.path.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from app import wal  # noqa: E402


def curve_payload(version: int, points: int) -> bytes:
    loading = [
        {
            "setpoint_nm": round(i * 100.0 / max(points - 1, 1), 3),
            "indicated_nm": round(
                i * 100.0 / max(points - 1, 1) * (1.0 + 0.0004 * version) + 0.1, 4
            ),
        }
        for i in range(points)
    ]
    unloading = list(reversed(loading))
    return json.dumps(
        {
            "curves": {"loading": loading, "unloading": unloading},
            "committed_at": f"2026-01-01T00:00:{version:02d}+00:00",
        },
        separators=(",", ":"),
    ).encode("utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--station", default="st-1")
    ap.add_argument("--versions", type=int, default=5,
                    help="number of curve versions in the old WAL")
    ap.add_argument("--corrupt-version", type=int, default=None,
                    help="version whose payload is corrupted (default: middle)")
    ap.add_argument("--points", type=int, default=6,
                    help="points per curve (2..5000)")
    ap.add_argument("--json-dir", default=None,
                    help="optional dir for per-version JSON payload files")
    args = ap.parse_args()

    if args.versions < 3:
        ap.error("--versions must be >= 3 so a middle record can be corrupted")
    if not 2 <= args.points <= 5000:
        ap.error("--points must be in [2, 5000]")
    corrupt_v = args.corrupt_version or (args.versions // 2 + 1)
    if not 1 < corrupt_v < args.versions:
        ap.error("--corrupt-version must be a middle record (1 < v < versions)")

    wal_dir = os.path.join(args.data_dir, "wal")
    os.makedirs(wal_dir, exist_ok=True)
    wal_path = os.path.join(wal_dir, f"{args.station}.wal")
    if os.path.exists(wal_path):
        os.remove(wal_path)
    if args.json_dir:
        os.makedirs(args.json_dir, exist_ok=True)

    corrupt_offset = None
    corrupt_length = None
    with open(wal_path, "wb") as f:
        for v in range(1, args.versions + 1):
            payload = curve_payload(v, args.points)
            data = wal.encode_record(v, 1_700_000_000_000_000_000 + v, payload)
            if v == corrupt_v:
                corrupt_offset = f.tell()
                corrupt_length = len(data)
                # Flip payload bytes only; header (24 B) and CRC (last 4 B)
                # stay untouched, length stays correct, record stays whole.
                first_payload = wal.HEADER.size
                second_payload = wal.HEADER.size + max(1, len(payload) // 2)
                data = (
                    data[:first_payload]
                    + bytes([data[first_payload] ^ 0xFF])
                    + data[first_payload + 1 : second_payload]
                    + bytes([data[second_payload] ^ 0x5A])
                    + data[second_payload + 1 :]
                )
            f.write(data)
            if args.json_dir:
                body = json.loads(payload)
                with open(
                    os.path.join(args.json_dir, f"{args.station}-v{v}.json"), "w"
                ) as jf:
                    json.dump(body["curves"], jf)
        f.flush()
        os.fsync(f.fileno())
    wal.fsync_dir(wal_dir)

    print(
        json.dumps(
            {
                "wal": wal_path,
                "station": args.station,
                "versions": args.versions,
                "corrupt_version": corrupt_v,
                "corrupt_offset": corrupt_offset,
                "corrupt_length": corrupt_length,
                "file_size": os.path.getsize(wal_path),
            },
            indent=2,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
