#!/usr/bin/env python3
"""Block-uniform two-phase trace on the **combined 150M** key universe.

Key universe: ``genome_combined_150M.bin`` (file-order first 50M + last 100M from
200M source; **not** globally smallest/largest by sort).

Pipeline:
  1. Load 150M keys, **global** sort -> contiguous blocks of ``block_size``.
  2. Uniform shuffle over **all** blocks (without replacement); expand each block
     in ascending key order into one 150M-key trace.
  3. Split trace: first 50M keys -> Phase1 bin, next 100M -> Phase2 bin.

Unlike the old sorted-min/max per-phase block pools, blocks span the full 150M
sorted key range; phases are only a **prefix/suffix split of the visit trace**.
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import numpy as np

N_UNIVERSE = 150_000_000
N_PHASE1 = 50_000_000
N_PHASE2 = 100_000_000
DEFAULT_BLOCK_SIZE = 500_000
WRITE_CHUNK_KEYS = 512_000


def write_trace_from_blocks(
    sorted_keys: np.ndarray,
    block_ids: np.ndarray,
    block_size: int,
    output: Path,
    write_chunk_keys: int = WRITE_CHUNK_KEYS,
) -> None:
    n = block_size
    trace_keys = block_ids.size * n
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


def split_trace_to_phases(trace_path: Path, out_dir: Path, prefix: str, tag: str) -> tuple[Path, Path]:
    """Copy trace[0:50M] and trace[50M:150M] to phase bins."""
    want = N_UNIVERSE * 8
    if trace_path.stat().st_size != want:
        raise SystemExit(f"bad trace: {trace_path}")
    trace_p1 = out_dir / f"{prefix}_phase1_uniform_{tag}_50M.bin"
    trace_p2 = out_dir / f"{prefix}_phase2_uniform_{tag}_100M.bin"
    chunk = 2_000_000
    mm = np.memmap(trace_path, dtype=np.uint64, mode="r", shape=(N_UNIVERSE,))
    with open(trace_p1, "wb") as f1:
        for off in range(0, N_PHASE1, chunk):
            n = min(chunk, N_PHASE1 - off)
            f1.write(mm[off : off + n].astype(np.uint64, copy=False).tobytes())
    with open(trace_p2, "wb") as f2:
        for off in range(N_PHASE1, N_UNIVERSE, chunk):
            n = min(chunk, N_UNIVERSE - off)
            f2.write(mm[off : off + n].astype(np.uint64, copy=False).tobytes())
    return trace_p1, trace_p2


def uniform_block_visit_order(rng: np.random.Generator, num_blocks: int) -> np.ndarray:
    return rng.permutation(num_blocks).astype(np.uint32)


def main() -> None:
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument(
        "--input",
        type=Path,
        default=Path("/dev/shm/genome_combined_150M.bin"),
        help="150M uint64 key universe",
    )
    ap.add_argument("--prefix", type=str, default="genome")
    ap.add_argument("--out-dir", type=Path, default=Path("/dev/shm"))
    ap.add_argument(
        "-n",
        "--block-size",
        type=int,
        default=DEFAULT_BLOCK_SIZE,
        help="keys per block (must divide 150M)",
    )
    ap.add_argument("--seed", type=int, default=42, help="RNG for block shuffle")
    ap.add_argument(
        "--keep-trace",
        action="store_true",
        help="keep intermediate 150M combined trace .bin",
    )
    ap.add_argument(
        "--trace-out",
        type=Path,
        default=None,
        help="optional 150M trace path (default: out-dir/prefix_uniform_{tag}_150M.bin)",
    )
    args = ap.parse_args()

    block_size = args.block_size
    if block_size <= 0:
        raise SystemExit("--block-size must be positive")
    if N_UNIVERSE % block_size != 0:
        raise SystemExit(f"block_size {block_size} must divide universe {N_UNIVERSE}")

    inp = args.input
    want_in = N_UNIVERSE * 8
    if not inp.is_file() or inp.stat().st_size != want_in:
        raise SystemExit(f"bad input: {inp} (want {want_in} bytes)")

    num_blocks = N_UNIVERSE // block_size
    if N_PHASE1 % block_size != 0 or N_PHASE2 % block_size != 0:
        raise SystemExit("block_size must divide 50M and 100M for phase split")
    p1_blocks = N_PHASE1 // block_size
    p2_blocks = N_PHASE2 // block_size
    if p1_blocks + p2_blocks != num_blocks:
        raise SystemExit("phase block counts must sum to total blocks")

    t0 = time.time()
    print(f"Input universe: {inp} ({N_UNIVERSE:,} keys)")
    print(f"  Global blocks: {num_blocks} x {block_size:,} (= Phase1 {p1_blocks} + Phase2 {p2_blocks})")

    src = np.memmap(inp, dtype=np.uint64, mode="r", shape=(N_UNIVERSE,))
    print(f"Global argsort {N_UNIVERSE:,} keys (mergesort) ...")
    order = np.argsort(src, kind="mergesort")
    sorted_keys = np.array(src[order], dtype=np.uint64)
    del order, src
    print(
        f"  Sorted range: {int(sorted_keys[0])} .. {int(sorted_keys[-1])} "
        f"(block0 .. block{num_blocks - 1})"
    )

    rng = np.random.default_rng(args.seed)
    tag = f"global_n{block_size // 1000}k" if block_size % 1000 == 0 else f"global_n{block_size}"
    out = args.out_dir
    trace_path = args.trace_out or (out / f"{args.prefix}_uniform_{tag}_150M.bin")

    print(f"Uniform block shuffle seed={args.seed} (all {num_blocks} blocks, no replacement)")
    block_ids = uniform_block_visit_order(rng, num_blocks)

    print(f"Writing 150M trace -> {trace_path} ...")
    write_trace_from_blocks(sorted_keys, block_ids, block_size, trace_path)

    print("Splitting trace into Phase1 (first 50M) / Phase2 (next 100M) ...")
    trace_p1, trace_p2 = split_trace_to_phases(trace_path, out, args.prefix, tag)

    print("Verification ...")
    m1 = np.memmap(trace_p1, dtype=np.uint64, mode="r", shape=(N_PHASE1,))
    m2 = np.memmap(trace_p2, dtype=np.uint64, mode="r", shape=(N_PHASE2,))
    u = np.unique(np.concatenate([m1, m2]))
    if u.size != N_UNIVERSE:
        raise SystemExit(f"expected {N_UNIVERSE} unique keys in phases, got {u.size}")
    if not np.array_equal(np.sort(u), np.sort(sorted_keys)):
        raise SystemExit("phase trace keys != input universe")

    if not args.keep_trace and trace_path.is_file():
        trace_path.unlink()
        print(f"  removed intermediate trace {trace_path}")

    elapsed = time.time() - t0
    print(f"\nDone in {elapsed:.1f}s")
    print(f"  Phase1 = trace prefix blocks 0..{p1_blocks - 1} in visit order ({N_PHASE1:,} keys)")
    print(f"  Phase2 = trace suffix blocks {p1_blocks}..{num_blocks - 1} ({N_PHASE2:,} keys)")
    for p in (trace_p1, trace_p2):
        print(f"  {p} ({p.stat().st_size // (1024 * 1024)} MiB)")
    if args.keep_trace and trace_path.is_file():
        print(f"  {trace_path} ({trace_path.stat().st_size // (1024 * 1024)} MiB)")


if __name__ == "__main__":
    main()
