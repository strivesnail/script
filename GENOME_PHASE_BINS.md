# genome 150M 合并键集 + 两阶段 trace

## 键宇宙（`genome_combined_150M.bin`）

从 200M 源文件 **按文件顺序** 取两段（**不是**全局排序后的最小/最大）：

| 段 | 源下标 | 键数 |
|----|--------|------|
| Phase1 段 | `[0, 50M)` | 50M |
| Phase2 段 | `[100M, 200M)` | 100M |
| 丢弃 | `[50M, 100M)` | 50M |

拼接为 **150M** 键：`/dev/shm/genome_combined_150M.bin`（约 1.12 GiB）。  
源 `genome-200M.bin` 已删除以省空间。

重新生成（需先下载 200M 源）：

```bash
cd /home/usr/test_environment/workplace
gdown 'https://drive.google.com/uc?id=1zc90sD6Pze8UM_XYDmNjzPLqmKly8jKl' -O /dev/shm/genome-200M.bin
python3 build_genome_combined_150M.py --delete-src
```

## Block trace 语义（新）

1. 在 **150M 合并键集** 上 **全局排序** → 连续 block（`block_size`）。
2. **全局** 对全部 block 抽样（uniform 或 Zipf），块内 **升序** 展开成一条 150M 写入 trace。
3. **两阶段** = trace 的 **前缀 50M** + **后缀 100M**（不是按键值大小分 phase）。

## 有序 / 随机套（旧 sorted min/max，可选）

脚本：`build_sorted_and_random_two_phase_bins.py`（本仓库根目录；需 200M 源；与 combined 键集 **不同**）  
批量 baseline：`run_genome_sorted_random_baseline_sweep.sh`。完整复现步骤见 `MIGRATION_AND_REPRODUCE.md`。

| 文件 | 说明 |
|------|------|
| `genome_phase1_sorted_50M.bin` | 全局排序后最小 50M |
| `genome_phase2_sorted_100M.bin` | 全局排序后最大 100M |
| `genome_phase{1,2}_random_*.bin` | 相同键集、shuffle 写入序 |

## Block uniform（全局 block → 切 phase）

脚本：`build_block_uniform_same_keys_two_phase.py`

```bash
cd /home/usr/test_environment/workplace

python3 build_block_uniform_same_keys_two_phase.py \
  --input /dev/shm/genome_combined_150M.bin \
  --block-size 500000 --seed 42

# 示例：block_size=10000
python3 build_block_uniform_same_keys_two_phase.py \
  --input /dev/shm/genome_combined_150M.bin \
  --block-size 10000 --seed 42
```

输出（`global` 表示全局 block 池）：

- `genome_phase1_uniform_global_n500k_50M.bin`
- `genome_phase2_uniform_global_n500k_100M.bin`

Benchmark：

```bash
env -u TWO_PHASE_PRESET \
  PHASE1_KEY_FILE=/dev/shm/genome_phase1_uniform_global_n500k_50M.bin \
  PHASE2_KEY_FILE=/dev/shm/genome_phase2_uniform_global_n500k_100M.bin \
  PHASE2_KEY_DISTRIBUTION=uniform \
  TWO_PHASE_TEST_LOG_ROOT=/dev/shm/two_phase_runs_genome_global_n500k \
  bash test_two_phase_write_small.sh --compaction-pri BCS
```

## Block Zipfian（全局 block → 可选切 phase）

脚本：`build_block_zipfian_trace.py`（输入默认改为 combined 150M）

```bash
python3 build_block_zipfian_trace.py \
  --input /dev/shm/genome_combined_150M.bin \
  --output /dev/shm/genome_block_zipf_s2.5_trace150M_n1.bin \
  --block-size 1 \
  --zipfian-s 2.5 \
  --trace-keys 150000000 \
  --seed 42 \
  --phase1-out /dev/shm/genome_phase1_zipf_global_n1_50M.bin \
  --phase2-out /dev/shm/genome_phase2_zipf_global_n1_100M.bin
```

## samekeys sweep

`run_genome_samekeys_block_sweep.sh` 中的 `PHASE*_KEY_FILE` 需指向新的 `global_*` phase 文件（或改脚本默认路径）。
