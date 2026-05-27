#!/usr/bin/env python3
"""Build genome_combined_150M.bin from genome-200M.bin (file order, not sorted min/max).

Segments:
  Phase1 keys: source indices [0, 50M)
  Phase2 keys: source indices [100M, 200M)  (skip middle [50M, 100M))

Output: concat(phase1, phase2) -> 150M uint64 little-endian .bin
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np

N_SRC = 200_000_000
N_P1 = 50_000_000
N_P2 = 100_000_000
P2_START = 100_000_000
WRITE_CHUNK = 2_000_000


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src", type=Path, default=Path("/dev/shm/genome-200M.bin"))
    ap.add_argument("--out", type=Path, default=Path("/dev/shm/genome_combined_150M.bin"))
    ap.add_argument("--delete-src", action="store_true", help="remove --src after success")
    args = ap.parse_args()

    want_src = N_SRC * 8
    if not args.src.is_file() or args.src.stat().st_size != want_src:
        raise SystemExit(f"bad source: {args.src} (want {want_src} bytes)")

    t0 = time.time()
    mm = np.memmap(args.src, dtype=np.uint64, mode="r", shape=(N_SRC,))
    p1 = mm[:N_P1]
    p2 = mm[P2_START : P2_START + N_P2]

    want_out = (N_P1 + N_P2) * 8
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with open(args.out, "wb") as f:
        for off in range(0, N_P1, WRITE_CHUNK):
            n = min(WRITE_CHUNK, N_P1 - off)
            f.write(p1[off : off + n].astype(np.uint64, copy=False).tobytes())
        for off in range(0, N_P2, WRITE_CHUNK):
            n = min(WRITE_CHUNK, N_P2 - off)
            f.write(p2[off : off + n].astype(np.uint64, copy=False).tobytes())

    if args.out.stat().st_size != want_out:
        raise SystemExit("output size mismatch")

    c = np.memmap(args.out, dtype=np.uint64, mode="r", shape=(N_P1 + N_P2,))
    overlap = np.intersect1d(p1, p2).size
    print(f"Wrote {args.out} ({want_out / 2**30:.2f} GiB) in {time.time() - t0:.1f}s")
    print(f"  [0, {N_P1}) + [{P2_START}, {P2_START + N_P2}); skipped middle {P2_START - N_P1:,} keys")
    print(f"  overlap between segments: {overlap}")
    print(f"  combined[0]={c[0]} .. [{N_P1 - 1}]={c[N_P1 - 1]} | [{N_P1}]={c[N_P1]} .. [{N_P1 + N_P2 - 1}]={c[-1]}")

    if args.delete_src:
        args.src.unlink()
        print(f"  removed {args.src}")


if __name__ == "__main__":
    main()
