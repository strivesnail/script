# 脚本仓库迁移与 genome sorted+random 实验复现

仓库：`https://github.com/strivesnail/script.git`  
建议克隆路径：`/home/<user>/scripts_for_other_machine`（下文记为 `$SCRIPT`）

---

## 一、每个文件的用途

### 编译

| 文件 | 用途 |
|------|------|
| **`compile_rocksdb_complete.sh`** | **主用**：`make clean` + `static_lib`（`ROCKSDB_ML_PREDICT_PYTHON=1`、RTTI）→ 链 `librocksdb.a` 编 `rocksdb_bench`。改 RocksDB `.cc` 后必须走此脚本。 |
| `compile_all.sh` | 轻量一键：不 clean、不设 ML 标志；新机快速验证用。 |
| `eval-rocksdb/compile.sh` | 仅编 bench（假定 `librocksdb.a` 已存在）。 |
| `eval-rocksdb/compile_with_custom_rocksdb.sh` | 调用 `compile.sh` 的薄封装。 |
| `eval-rocksdb/rocksdb_bench.cpp` | 两阶段写入 benchmark 主程序。 |
| `eval-rocksdb/util.h` / `slice.h` / `indexkey.h` | bench 本地头文件。 |
| `eval-rocksdb/README.md` | eval-rocksdb 编译说明。 |

### 数据生成（Python，需 `numpy`）

| 文件 | 用途 |
|------|------|
| **`build_sorted_and_random_two_phase_bins.py`** | **sorted+random 实验**：对 200M 源全局排序 → Phase1 最小 50M、Phase2 最大 100M；写出 sorted 升序套 + random 同键集 shuffle 套（共 4 个 `.bin`）。 |
| `build_genome_combined_150M.py` | 新键宇宙：源文件序前 50M + 后 100M → `genome_combined_150M.bin`（**与 sorted 键集不同**）。 |
| `build_block_uniform_same_keys_two_phase.py` | 在 combined 150M 上全局 block 均匀抽样 → phase1/phase2 trace。 |
| `build_block_zipfian_trace.py` | 在 combined 150M 上全局 block Zipf 抽样 → 可选 `--phase1-out` / `--phase2-out`。 |

### 运行与扫参

| 文件 | 用途 |
|------|------|
| **`test_two_phase_write_small.sh`** | 核心：Phase1 50M + Phase2 100M 两阶段写；支持 `--compaction-pri`、`TWO_PHASE_PRESET`、too-far 阈值/预算等环境变量。 |
| **`run_genome_sorted_random_baseline_sweep.sh`** | sorted + random 各跑 MOR/BCS/OLSEQ/OSSEQ/RR 真 baseline（`CUSTOM_CC=0`），日志在 `/dev/shm/two_phase_runs_genome_*`。 |
| `run_genome_global_baseline_sweep.sh` | combined 150M 的 zipf/uniform global block 两套 baseline sweep。 |
| `run_multiple_save_logs.sh` | 多组实验批量跑并保存日志（默认 `/dev/shm/two_phase_features_runs`）。 |
| `extract_baseline_too_far_thresholds.py` | 从 baseline Phase2 LOG 提取 L1–L5 寿命分位 → 生成 `ROCKSDB_TOO_FAR_THRESHOLDS_SEC`（model-base 用）。 |
| `cleanup_root_logs_to_shm.sh` | 把根分区大日志链到 `/dev/shm`，省磁盘。 |

### 文档

| 文件 | 用途 |
|------|------|
| `GENOME_PHASE_BINS.md` | genome 键集 / block trace / uniform / zipf 语义与命令示例。 |
| **`MIGRATION_AND_REPRODUCE.md`** | 本文件：新机部署 + sorted+random 复现步骤。 |

### 不在本仓库、需单独准备

| 组件 | 说明 |
|------|------|
| **RocksDB 源码** | `git clone` + 分支 **`model`**（例：`$HOME/test_environment/rocksdb`）。 |
| **数据库目录** | 默认 `$HOME/fdp-ssd/db1`（FDP/SSD 实验盘）；可用 `HOST_DB_DIR` 覆盖。 |
| **ML 模型目录** | `test_two_phase_write_small.sh` 默认 `$SCRIPT/models_69`（仅 model-base / ML 相关时需要）。 |

---

## 二、另一台机器：从零部署

### 0. 硬件与系统假设

- Linux，有足够 **RAM**（生成 sorted 键集时对 200M `uint64` 做全局 `argsort`，建议 ≥32GB 可用内存）。
- **`/dev/shm`** 放数据集与日志（重启丢失；约需 5–8GB 空闲）。
- 持久盘：RocksDB DB 目录（如 `/home/<user>/fdp-ssd/db1`）。
- 可选：FDP / 定制内核（与原先实验环境一致时结果才可严格对比）。

### 1. 系统依赖

```bash
# Ubuntu/Debian 示例
sudo apt-get update
sudo apt-get install -y build-essential g++ make cmake git pkg-config \
  libgflags-dev libtbb-dev liburing-dev python3-dev python3-pip \
  zlib1g-dev libbz2-dev libsnappy-dev libzstd-dev liblz4-dev

pip3 install numpy gdown   # 或 apt install python3-numpy
```

### 2. 克隆仓库

```bash
export HOME_ROOT=/home/<你的用户名>    # 全文统一用这个
cd "$HOME_ROOT"
git clone https://github.com/strivesnail/script.git scripts_for_other_machine
export SCRIPT="$HOME_ROOT/scripts_for_other_machine"
```

### 3. 克隆并编译 RocksDB（model 分支）

```bash
cd "$HOME_ROOT"
git clone <你的-rocksdb-仓库-URL> test_environment/rocksdb
cd test_environment/rocksdb
git checkout model
git pull

cd "$SCRIPT"
export ROCKSDB_DIR="$HOME_ROOT/test_environment/rocksdb"
bash compile_rocksdb_complete.sh
# 产物: $ROCKSDB_DIR/librocksdb.a 与 $SCRIPT/eval-rocksdb/rocksdb_bench
export ROCKSDB_BIN="$SCRIPT/eval-rocksdb/rocksdb_bench"
```

### 4. 准备 DB 目录

```bash
sudo mkdir -p "$HOME_ROOT/fdp-ssd/db1"
sudo chown "$USER:$USER" "$HOME_ROOT/fdp-ssd/db1"
export HOST_DB_DIR="$HOME_ROOT/fdp-ssd/db1"
```

### 5. 环境变量（建议写入 `~/.bashrc` 或每次实验前 `export`）

```bash
export HOME_ROOT=/home/<user>
export SCRIPT="$HOME_ROOT/scripts_for_other_machine"
export ROCKSDB_DIR="$HOME_ROOT/test_environment/rocksdb"
export ROCKSDB_BIN="$SCRIPT/eval-rocksdb/rocksdb_bench"
export HOST_DB_DIR="$HOME_ROOT/fdp-ssd/db1"
```

### 6. 单次 smoke test（可选，用小数据前先确认 bench 能跑）

确认 `rocksdb_bench --help` 正常后，再进入下方 genome 全流程。

---

## 三、复现 genome **sorted + random** 实验（详细计划）

> **语义**：对 200M 键全局排序后，Phase1 = **最小 50M**（sorted 写入为升序；random 为同键集 shuffle），Phase2 = **最大 100M**（sorted 升序 / random shuffle）。中间 50M 键不用。  
> Phase1/Phase2 在 bench 里均为 **`--key_distribution=uniform`**，写入顺序完全由 `.bin` 键序文件决定。

### 阶段 A：下载源数据

| 步骤 | 命令 | 说明 |
|------|------|------|
| A1 | `pip3 install gdown numpy` | 若未装 |
| A2 | 下载 200M genome | 约 **1.6 GiB** |

```bash
gdown 'https://drive.google.com/uc?id=1zc90sD6Pze8UM_XYDmNjzPLqmKly8jKl' \
  -O /dev/shm/genome-200M.bin
```

| A3 | 校验大小 | `stat -c%s /dev/shm/genome-200M.bin` 应为 **1600000000**（200M×8 字节） |

### 阶段 B：生成 4 个键序文件

| 步骤 | 命令 | 耗时/资源 |
|------|------|-----------|
| B1 | 进入脚本目录 | `cd "$SCRIPT"` |
| B2 | 运行生成脚本 | 全局排序，CPU+内存密集，约 **数分钟～十几分钟** |

```bash
python3 build_sorted_and_random_two_phase_bins.py \
  --src /dev/shm/genome-200M.bin \
  --out-dir /dev/shm \
  --prefix genome \
  --seed 42
```

| B3 | 检查输出 | 应存在以下 4 个文件 |

```
/dev/shm/genome_phase1_sorted_50M.bin    # 400 MiB
/dev/shm/genome_phase2_sorted_100M.bin   # 800 MiB
/dev/shm/genome_phase1_random_50M.bin
/dev/shm/genome_phase2_random_100M.bin
```

| B4 | 释放源文件（可选） | `rm -f /dev/shm/genome-200M.bin` 省 1.6GB |

### 阶段 C：编译（若尚未做或改过 RocksDB）

```bash
cd "$SCRIPT"
export ROCKSDB_DIR="$HOME_ROOT/test_environment/rocksdb"
bash compile_rocksdb_complete.sh
export ROCKSDB_BIN="$SCRIPT/eval-rocksdb/rocksdb_bench"
```

### 阶段 D：跑 baseline sweep（sorted + random × 5 policies）

与原先本机 sweep 对齐的默认：

- `VALUE_SIZE=500`
- `PHASE2_KEY_DISTRIBUTION=uniform`
- `TWO_PHASE_PRESET` 清空（真 baseline，`CUSTOM_CC=0`）
- 5 个 compaction_pri：**MOR BCS OLSEQ OSSEQ RR**
- 每轮后清空 `HOST_DB_DIR`

```bash
cd "$SCRIPT"
export HOME_ROOT HOST_DB_DIR ROCKSDB_BIN
export VALUE_SIZE=500

# 全量 2×5=10 次（耗时长，建议 tmux/screen）
bash run_genome_sorted_random_baseline_sweep.sh
```

**只跑其中一套或几个 policy：**

```bash
WORKLOAD_LIST="sorted" bash run_genome_sorted_random_baseline_sweep.sh
WORKLOAD_LIST="random" PRI_LIST="MOR BCS" bash run_genome_sorted_random_baseline_sweep.sh
```

**单次手动跑（示例：sorted + MOR）：**

```bash
export PHASE1_KEY_FILE=/dev/shm/genome_phase1_sorted_50M.bin
export PHASE2_KEY_FILE=/dev/shm/genome_phase2_sorted_100M.bin
export PHASE2_KEY_DISTRIBUTION=uniform
export VALUE_SIZE=500
export TWO_PHASE_TEST_LOG_ROOT=/dev/shm/two_phase_runs_genome_sorted_vs500

env -u TWO_PHASE_PRESET \
  bash "$SCRIPT/test_two_phase_write_small.sh" --compaction-pri MOR
```

random 套只需把 `PHASE1/PHASE2_KEY_FILE` 换成 `*_random_*.bin`。

### 阶段 E：日志位置与结果查看

| 内容 | 路径模式 |
|------|----------|
| 测试 tee 日志 | `/dev/shm/two_phase_runs_genome_<sorted\|random>_vs500/baseline/<PRI>/test_two_phase_write_*.log` |
| 拷贝的 RocksDB LOG | `/dev/shm/two_phase_log_read_genome_<sorted\|random>_vs500_<PRI>/LOG_phase*` |

在日志中搜 Phase2 吞吐，例如：

```bash
grep -E "Phase2|writes completed|Mop/s" \
  /dev/shm/two_phase_runs_genome_sorted_vs500/baseline/MOR/*.log | tail -20
```

### 阶段 F（可选）：model-base（p25 阈值 + pct100）

1. 先跑完对应 PRI 的 **baseline**，用 Phase2 LOG 提阈值：

```bash
python3 extract_baseline_too_far_thresholds.py \
  --log /dev/shm/two_phase_log_read_genome_sorted_vs500_MOR/LOG_phase2_XXXXXX \
  --pri MOR --percentile 25
```

2. 再跑 model（注意 budget 格式为 **`100/100`**，不是 `100/10`）：

```bash
export TWO_PHASE_PRESET=model-base
export ROCKSDB_TOO_FAR_THRESHOLDS_SEC='<上一步输出的五元组>'
export ROCKSDB_TOO_FAR_BUDGET=100/100
export PHASE1_KEY_FILE=/dev/shm/genome_phase1_sorted_50M.bin
export PHASE2_KEY_FILE=/dev/shm/genome_phase2_sorted_100M.bin
export PHASE2_KEY_DISTRIBUTION=uniform
export VALUE_SIZE=500
export TWO_PHASE_TEST_LOG_ROOT=/dev/shm/two_phase_runs_genome_sorted_model_vs500

bash "$SCRIPT/test_two_phase_write_small.sh" --compaction-pri MOR
```

---

## 四、时间与磁盘粗算

| 项目 | 粗算 |
|------|------|
| 下载 | 1.6 GB |
| 键序文件 | ~3.6 GB（4 个 bin） |
| 单次两阶段写 | 150M keys × value_size；`VALUE_SIZE=500` 时 DB 增长可观 |
| 全 sweep 10 次 | 数小时级（视 SSD/FDP 而定） |
| 日志 | 建议全程 `/dev/shm`；根分区满时用 `cleanup_root_logs_to_shm.sh` |

---

## 五、常见问题

1. **`Phase1 数据集不存在`**：未设 `PHASE1_KEY_FILE` 或路径错；genome 实验必须显式指向 `/dev/shm/genome_phase*_*.bin`。  
2. **`db1` 权限 / root 属主**：`sudo chown -R $USER:$USER $HOST_DB_DIR` 或 sweep 里 `SKIP_DB_CLEANUP=1` 仅调试用。  
3. **库与 bench 不同步**：改 C++ 后必须 `bash compile_rocksdb_complete.sh`。  
4. **sorted 与 combined 150M 勿混用**：sorted 实验 **不需要** `build_genome_combined_150M.py`；那是 global block / zipf 路线。

---

## 六、检查清单（复现前打勾）

- [ ] `script` 仓库已 clone，`build_sorted_and_random_two_phase_bins.py` 存在  
- [ ] RocksDB `model` 分支已编译，`compile_rocksdb_complete.sh` 成功  
- [ ] `rocksdb_bench` 路径已 `export ROCKSDB_BIN=...`  
- [ ] `/dev/shm/genome-200M.bin` 大小 1600000000  
- [ ] 4 个 `genome_phase*_*.bin` 已在 `/dev/shm`  
- [ ] `HOST_DB_DIR` 可写且每轮可清空  
- [ ] `VALUE_SIZE=500` 与历史实验一致（若要对比旧结果）
