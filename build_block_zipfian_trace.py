#!/usr/bin/env python3
"""Build a block-level Zipfian access trace from a uint64 key dataset.

Pipeline:
  1. Load keys, global sort (stable mergesort).
  2. Split sorted keys into fixed-size blocks (n keys each); drop tail remainder.
  3. Choose block visit order:
     - s <= ZIPFIAN_S_SKEW_MIN: strict uniform, shuffle all blocks, take first
       num_samples without replacement (each block at most once).
     - s > min: shuffle rank->block (hotspot decoupled from key magnitude), Zipf(s)
       on ranks with replacement, map to physical block ids.
  4. Expand each sampled block in ascending key order into the output trace.

Output: little-endian uint64 .bin (compatible with PHASE2_KEY_FILE).
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np

DEFAULT_TRACE_KEYS = 150_000_000
DEFAULT_ZIPFIAN_S = 1.0
ZIPFIAN_S_SKEW_MIN = 0.55
ZIPFIAN_S_SKEW_MAX = 2.50

# ~4 MiB of uint64 keys per write batch when expanding trace
WRITE_CHUNK_KEYS = 512_000


def is_uniform_s(zipfian_s: float) -> bool:
    """True when s is at the flat end of the range -> strict uniform block sampling."""
    return zipfian_s <= ZIPFIAN_S_SKEW_MIN


def block_zipf_weights(num_blocks: int, zipfian_s: float) -> np.ndarray:
    if num_blocks <= 0:
        raise ValueError("num_blocks must be positive")
    if zipfian_s <= 0:
        raise ValueError("zipfian_s must be positive")
    if is_uniform_s(zipfian_s):
        return np.full(num_blocks, 1.0 / num_blocks, dtype=np.float64)
    ranks = np.arange(1, num_blocks + 1, dtype=np.float64)
    weights = 1.0 / (ranks**zipfian_s)
    weights /= weights.sum()
    return weights


def sample_block_ids(
    rng: np.random.Generator,
    num_blocks: int,
    num_samples: int,
    zipfian_s: float,
    rank_to_block: np.ndarray,
) -> np.ndarray:
    """Return physical block ids for each visit."""
    if is_uniform_s(zipfian_s):
        if num_samples > num_blocks:
            raise SystemExit(
                f"uniform mode (s<={ZIPFIAN_S_SKEW_MIN}): need num_samples <= num_blocks "
                f"for sampling without replacement ({num_samples:,} > {num_blocks:,}). "
                f"Increase --block-size or lower --trace-keys."
            )
        perm = rng.permutation(num_blocks)
        return perm[:num_samples].astype(np.uint32)

    weights = block_zipf_weights(num_blocks, zipfian_s)
    zipf_ranks = rng.choice(num_blocks, size=num_samples, p=weights, replace=True)
    return rank_to_block[zipf_ranks].astype(np.uint32)


def write_trace_from_blocks(
    sorted_keys: np.ndarray,
    block_ids: np.ndarray,
    block_size: int,
    output: Path,
    write_chunk_keys: int = WRITE_CHUNK_KEYS,
) -> None:
    """Expand block_ids into a key trace and stream to disk."""
    n = block_size
    num_samples = block_ids.size
    trace_keys = num_samples * n
    output.parent.mkdir(parents=True, exist_ok=True)

    buf_cap = max(n, write_chunk_keys)
    buf = np.empty(buf_cap, dtype=np.uint64)
    buf_len = 0

    with open(output, "wb") as f:
        for bid in block_ids:
            off = int(bid) * n
            chunk = sorted_keys[off : off + n]
            clen = chunk.size
            if buf_len + clen > buf_cap:
                if buf_len:
                    f.write(buf[:buf_len].tobytes())
                f.write(chunk.tobytes())
                buf_len = 0
            else:
                buf[buf_len : buf_len + clen] = chunk
                buf_len += clen
        if buf_len:
            f.write(buf[:buf_len].tobytes())

    want = trace_keys * 8
    got = output.stat().st_size
    if got != want:
        raise SystemExit(f"output size mismatch: {got} bytes (want {want})")


def print_block_hit_stats(block_ids: np.ndarray, num_blocks: int, top_k: int = 10) -> None:
    counts = np.bincount(block_ids.astype(np.int64), minlength=num_blocks)
    total = block_ids.size
    top_idx = np.argsort(-counts)[:top_k]
    print(f"Block hit stats ({total:,} samples, {num_blocks:,} blocks):")
    print(f"  {'rank':<6} {'block_id':<12} {'hits':<14} {'pct':<10}")
    for r, bid in enumerate(top_idx, start=1):
        h = int(counts[bid])
        pct = 100.0 * h / total if total else 0.0
        print(f"  {r:<6} {bid:<12,} {h:<14,} {pct:.4f}%")


def main() -> None:
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument("--input", type=Path, required=True, help="source uint64 key .bin")
    ap.add_argument("--output", type=Path, required=True, help="output trace uint64 .bin")
    ap.add_argument(
        "-n",
        "--block-size",
        type=int,
        required=True,
        help="keys per block (must divide --trace-keys)",
    )
    ap.add_argument(
        "--trace-keys",
        type=int,
        default=DEFAULT_TRACE_KEYS,
        help="total keys in output trace",
    )
    ap.add_argument(
        "-s",
        "--zipfian-s",
        type=float,
        default=DEFAULT_ZIPFIAN_S,
        help=(
            f"Zipf exponent on block ranks when s>{ZIPFIAN_S_SKEW_MIN}. "
            f"At s<={ZIPFIAN_S_SKEW_MIN}: strict uniform, each block at most once "
            f"(requires trace_keys/block_size <= num_blocks). "
            f"Above min: random rank->block map + Zipf(s) with replacement. "
            f"Range: {ZIPFIAN_S_SKEW_MIN} (exact uniform) .. {ZIPFIAN_S_SKEW_MAX} (steep)"
        ),
    )
    ap.add_argument("--seed", type=int, default=42, help="RNG seed")
    ap.add_argument(
        "--n-keys",
        type=int,
        default=None,
        help="override key count (default: file_size / 8)",
    )
    ap.add_argument(
        "--skip-stats",
        action="store_true",
        help="skip block hit histogram",
    )
    ap.add_argument(
        "--dump-block-ids",
        type=Path,
        default=None,
        help="optional path to write sampled block ids as uint32 .bin",
    )
    ap.add_argument(
        "--write-chunk-keys",
        type=int,
        default=WRITE_CHUNK_KEYS,
        help="buffer size (keys) when streaming trace to disk",
    )
    ap.add_argument(
        "--phase1-out",
        type=Path,
        default=None,
        help="if set with --phase2-out: split trace into first 50M / next 100M keys",
    )
    ap.add_argument(
        "--phase2-out",
        type=Path,
        default=None,
        help="Phase2 bin (100M keys); requires --phase1-out",
    )
    args = ap.parse_args()

    n = args.block_size
    trace_keys = args.trace_keys
    zipfian_s = args.zipfian_s

    if n <= 0:
        raise SystemExit("--block-size must be positive")
    if trace_keys <= 0:
        raise SystemExit("--trace-keys must be positive")
    if trace_keys % n != 0:
        raise SystemExit(f"--trace-keys ({trace_keys}) must be divisible by --block-size ({n})")
    if zipfian_s <= 0:
        raise SystemExit("--zipfian-s must be positive")

    inp = args.input
    if not inp.is_file():
        raise SystemExit(f"input not found: {inp}")

    if args.n_keys is not None:
        n_keys = args.n_keys
        want_bytes = n_keys * 8
        if inp.stat().st_size != want_bytes:
            raise SystemExit(f"input size {inp.stat().st_size} != {want_bytes} for --n-keys {n_keys}")
    else:
        if inp.stat().st_size % 8 != 0:
            raise SystemExit(f"input size not multiple of 8: {inp}")
        n_keys = inp.stat().st_size // 8

    n_use = (n_keys // n) * n
    dropped = n_keys - n_use
    num_blocks = n_use // n
    if num_blocks < 1:
        raise SystemExit(f"not enough keys for one block: n_keys={n_keys}, block_size={n}")

    num_samples = trace_keys // n

    t0 = time.time()
    print(f"Input: {inp} ({n_keys:,} keys)")
    if dropped:
        print(f"  Warning: dropping {dropped:,} trailing keys (not forming a full block)")
    print(f"  Usable keys: {n_use:,} -> {num_blocks:,} blocks of {n:,}")
    uniform_mode = is_uniform_s(zipfian_s)
    print(f"  Zipfian s={zipfian_s}, seed={args.seed}")
    if uniform_mode:
        print(
            f"  Mode: strict uniform (s<={ZIPFIAN_S_SKEW_MIN}), "
            f"without replacement — each block at most once"
        )
    else:
        print(f"  Mode: Zipf(s) on shuffled ranks, with replacement")
    print(f"  Trace: {trace_keys:,} keys = {num_samples:,} block visits")

    print("Loading mmap ...")
    src = np.memmap(inp, dtype=np.uint64, mode="r", shape=(n_keys,))

    print(f"Global argsort {n_keys:,} keys (mergesort) ...")
    order = np.argsort(src, kind="mergesort")

    print("Materialize sorted keys (usable prefix) ...")
    sorted_keys = np.array(src[order[:n_use]], dtype=np.uint64)
    del order
    del src

    print(f"Block value range: block0=[{int(sorted_keys[0])}..{int(sorted_keys[n-1])}] "
          f"block{num_blocks-1}=[{int(sorted_keys[-n])}..{int(sorted_keys[-1])}]")

    rng = np.random.default_rng(args.seed)
    rank_to_block = np.arange(num_blocks, dtype=np.uint32)

    if uniform_mode:
        print("Uniform block sampling: shuffle all physical blocks, take prefix (no repeat)")
    else:
        print("Computing Zipf rank weights ...")
        weights = block_zipf_weights(num_blocks, zipfian_s)
        w0, w1 = float(weights[0]), float(weights[-1])
        print(f"  P(rank0)/P(rank{num_blocks - 1}) = {w0/w1:.6g}:1")
        rng.shuffle(rank_to_block)
        hot_block = int(rank_to_block[0])
        print("Random rank->block mapping (hotspot independent of key magnitude):")
        print(f"  rank0 (hottest) -> block {hot_block} "
              f"[{int(sorted_keys[hot_block * n])} .. {int(sorted_keys[hot_block * n + n - 1])}]")
        print(f"  rank{num_blocks - 1} (coldest) -> block {int(rank_to_block[-1])}")

    print(f"Sampling {num_samples:,} block ids ...")
    block_ids = sample_block_ids(rng, num_blocks, num_samples, zipfian_s, rank_to_block)
    if uniform_mode:
        uniq = int(np.unique(block_ids).size)
        print(f"  Unique blocks in trace: {uniq:,} (must equal {num_samples:,})")
        if uniq != num_samples:
            raise SystemExit("uniform mode: duplicate block id in sample (unexpected)")

    if args.dump_block_ids:
        args.dump_block_ids.parent.mkdir(parents=True, exist_ok=True)
        block_ids.tofile(args.dump_block_ids)
        print(f"  Wrote block ids: {args.dump_block_ids} ({block_ids.size * 4} bytes)")

    print(f"Expanding trace -> {args.output} ...")
    write_trace_from_blocks(
        sorted_keys,
        block_ids,
        n,
        args.output,
        write_chunk_keys=args.write_chunk_keys,
    )

    if not args.skip_stats:
        print_block_hit_stats(block_ids, num_blocks)

    if (args.phase1_out is None) ^ (args.phase2_out is None):
        raise SystemExit("provide both --phase1-out and --phase2-out, or neither")
    if args.phase1_out is not None:
        n_p1, n_p2 = 50_000_000, 100_000_000
        if trace_keys != n_p1 + n_p2:
            raise SystemExit(
                f"phase split needs --trace-keys {n_p1 + n_p2:,} "
                f"(got {trace_keys:,})"
            )
        if n_p1 % n != 0 or n_p2 % n != 0:
            raise SystemExit("block_size must divide 50M and 100M for phase split")
        print(f"Splitting trace -> {args.phase1_out} + {args.phase2_out} ...")
        mm = np.memmap(args.output, dtype=np.uint64, mode="r", shape=(trace_keys,))
        chunk = 2_000_000
        args.phase1_out.parent.mkdir(parents=True, exist_ok=True)
        with open(args.phase1_out, "wb") as f1:
            for off in range(0, n_p1, chunk):
                c = min(chunk, n_p1 - off)
                f1.write(mm[off : off + c].astype(np.uint64, copy=False).tobytes())
        with open(args.phase2_out, "wb") as f2:
            for off in range(n_p1, trace_keys, chunk):
                c = min(chunk, trace_keys - off)
                f2.write(mm[off : off + c].astype(np.uint64, copy=False).tobytes())
        print(f"  Phase1: first {n_p1:,} keys of trace")
        print(f"  Phase2: next {n_p2:,} keys of trace")

    elapsed = time.time() - t0
    out_sz = args.output.stat().st_size
    print(f"\nDone in {elapsed:.1f}s")
    print(f"  {args.output} ({out_sz:,} bytes, {trace_keys:,} keys)")


if __name__ == "__main__":
    main()
