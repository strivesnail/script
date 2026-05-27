#!/usr/bin/env python3
"""Build sorted and random Phase1/Phase2 key bins from a 200M uint64 source .bin.

Key sets (shared by sorted and random suites):
  Phase1: smallest 50M keys after global sort of 200M
  Phase2: largest 100M keys (sorted indices 100M..199,999,999)

Sorted suite: write keys in ascending order.
Random suite: same key sets, shuffled write order (seed-controlled).

Middle 50M keys (sorted indices 50M..99,999,999) are unused.
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np

N_SRC_DEFAULT = 200_000_000
N_PHASE1 = 50_000_000
N_PHASE2 = 100_000_000
P2_START = 100_000_000  # last 100M in sorted order


def write_uint64_bin(path: Path, keys: np.ndarray, chunk: int = 2_000_000) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        for off in range(0, keys.size, chunk):
            part = keys[off : off + chunk]
            f.write(part.astype(np.uint64, copy=False).tobytes())


def is_sorted_non_decreasing(keys: np.ndarray) -> bool:
    return bool(np.all(keys[1:] >= keys[:-1]))


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src", type=Path, default=Path("/dev/shm/genome-200M.bin"))
    ap.add_argument("--prefix", type=str, default="genome")
    ap.add_argument("--out-dir", type=Path, default=Path("/dev/shm"))
    ap.add_argument("--seed", type=int, default=42, help="RNG for random-suite shuffle")
    ap.add_argument("--n-src", type=int, default=N_SRC_DEFAULT)
    ap.add_argument("--keep-src", action="store_true", help="do not suggest deleting source")
    args = ap.parse_args()

    n_src = args.n_src
    want = n_src * 8
    if not args.src.is_file() or args.src.stat().st_size != want:
        raise SystemExit(f"bad source: {args.src} (want {want} bytes)")

    out = args.out_dir
    p1_sorted = out / f"{args.prefix}_phase1_sorted_50M.bin"
    p2_sorted = out / f"{args.prefix}_phase2_sorted_100M.bin"
    p1_random = out / f"{args.prefix}_phase1_random_50M.bin"
    p2_random = out / f"{args.prefix}_phase2_random_100M.bin"

    t0 = time.time()
    print(f"Loading source mmap: {args.src}")
    src = np.memmap(args.src, dtype=np.uint64, mode="r", shape=(n_src,))

    print(f"Global argsort {n_src} keys (mergesort) ...")
    order = np.argsort(src, kind="mergesort")

    p1_idx = order[:N_PHASE1]
    p2_idx = order[P2_START : P2_START + N_PHASE2]

    print("Extract Phase1 (smallest 50M) and Phase2 (largest 100M) key values ...")
    p1_keys = np.array(src[p1_idx], dtype=np.uint64)
    p2_keys = np.array(src[p2_idx], dtype=np.uint64)

    del order
    del p1_idx
    del p2_idx

    print(f"  Phase1 value range: {int(p1_keys[0])} .. {int(p1_keys[-1])}")
    print(f"  Phase2 value range: {int(p2_keys[0])} .. {int(p2_keys[-1])}")

    overlap = np.intersect1d(p1_keys, p2_keys)
    if overlap.size:
        raise SystemExit(f"Phase1/Phase2 overlap {overlap.size} keys (unexpected)")

    print("Writing sorted suite ...")
    write_uint64_bin(p1_sorted, p1_keys)
    write_uint64_bin(p2_sorted, p2_keys)

    print(f"Writing random suite (shuffle seed={args.seed}) ...")
    rng = np.random.default_rng(args.seed)
    p1_rand = p1_keys.copy()
    p2_rand = p2_keys.copy()
    rng.shuffle(p1_rand)
    rng.shuffle(p2_rand)
    write_uint64_bin(p1_random, p1_rand)
    write_uint64_bin(p2_random, p2_rand)

    print("Verification ...")
    s1 = np.memmap(p1_sorted, dtype=np.uint64, mode="r", shape=(N_PHASE1,))
    s2 = np.memmap(p2_sorted, dtype=np.uint64, mode="r", shape=(N_PHASE2,))
    r1 = np.memmap(p1_random, dtype=np.uint64, mode="r", shape=(N_PHASE1,))
    r2 = np.memmap(p2_random, dtype=np.uint64, mode="r", shape=(N_PHASE2,))

    if not is_sorted_non_decreasing(s1):
        raise SystemExit("sorted phase1 is not non-decreasing")
    if not is_sorted_non_decreasing(s2):
        raise SystemExit("sorted phase2 is not non-decreasing")
    if not np.array_equal(np.sort(s1), np.sort(r1)):
        raise SystemExit("phase1 sorted vs random key set mismatch")
    if not np.array_equal(np.sort(s2), np.sort(r2)):
        raise SystemExit("phase2 sorted vs random key set mismatch")

    print("  [OK] sorted monotonic; random suites same key sets as sorted")

    elapsed = time.time() - t0
    print(f"\nDone in {elapsed:.1f}s")
    for p in (p1_sorted, p2_sorted, p1_random, p2_random):
        print(f"  {p} ({p.stat().st_size} bytes)")
    if not args.keep_src:
        print(f"\nOptional: rm -f {args.src}  # free 1.6GB")


if __name__ == "__main__":
    main()
