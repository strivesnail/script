                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  #!/bin/bash
# 两阶段测试：默认 Phase1 50M uniform + Phase2 100M zipfian（键序 s055_shuf），保存 RocksDB LOG 供查看。
# （改小规模：调 PHASE1_NUM / PHASE2_NUM，并保证 KEY_ORDER_DIR / PHASE2_KEY_ORDER_DIR 下对应 bin 存在）
# 自定义 compaction / trivial move 重写：见下方 *_VAL（0=关）
#
# ---- level-base 下换 compaction policy（对比相同数据集）----
# ROCKSDB_HASH_HANDLE=0（默认）时为 level-base。compaction_pri 由 rocksdb_bench 读 ROCKSDB_COMPACTION_PRI。
# 命令行显式指定（推荐，且不会被 TWO_PHASE_PRESET 覆盖其中的 MOR/RR）：
#   bash test_two_phase_write_small.sh --compaction-pri RR
#   bash test_two_phase_write_small.sh -p OLSEQ
#   bash test_two_phase_write_small.sh --compaction-pri MOR   # kMinOverlappingRatio
# 支持的别名见 kernel-exp/eval-rocksdb/rocksdb_bench.cpp::CompactionPriFromEnv（如 MOR, RR, BCS, OLSEQ, OSSEQ, MIN）。
# 与环境变量二选一：亦可 export ROCKSDB_COMPACTION_PRI=RR 再运行（但若不设 --compaction-pri，
#   TWO_PHASE_PRESET=model-base 仍会强制 MOR；用 --compaction-pri 可锁定不被 preset 覆盖）。

set -euo pipefail

# 可选 CLI：--compaction-pri / -p；设置后 TWO_PHASE_PRESET 不再改写 ROCKSDB_COMPACTION_PRI
COMPACTION_PRI_LOCKED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --compaction-pri|-p)
      [ $# -ge 2 ] || {
        echo "用法: $0 [--compaction-pri|-p <MOR|RR|BCS|OLSEQ|OSSEQ|...>]" >&2
        exit 1
      }
      export ROCKSDB_COMPACTION_PRI="$2"
      COMPACTION_PRI_LOCKED=1
      shift 2
      ;;
    *)
      echo "未知参数: $1" >&2
      echo "用法: $0 [--compaction-pri|-p <value>]" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 新机迁移：export HOME_ROOT=/home/<user> 覆盖下列默认路径（见 migrate/setup_new_machine.sh）
HOME_ROOT="${HOME_ROOT:-/home/usr}"
# 挂载盘若曾为 root 属主，无法用当前用户轮转 LOG：sudo chown -R \"$USER\":\"$USER\" \"$HOST_DB_DIR\" 或改用可写路径
HOST_DB_DIR="${HOST_DB_DIR:-${HOME_ROOT}/fdp-ssd/db1}"
DB_DIR="${HOST_DB_DIR}"
ROCKSDB_LOG="${DB_DIR}/LOG"

# 总测试日志（tee）与 RocksDB LOG 拷贝默认写入 /dev/shm，减轻根分区占用（可用环境变量覆盖）
# 新布局（默认）：${TWO_PHASE_TEST_LOG_ROOT}/<baseline|p10|p25|p50|p60|p75|p90|p95|nofdp|too_far_other>/<MOR|BCS|...>/test_two_phase_write_*.log
# 若显式 export TWO_PHASE_TEST_LOG_DIR=某目录，则 tee 直接写入该目录（扁平，兼容旧用法）。
TWO_PHASE_TEST_LOG_ROOT="${TWO_PHASE_TEST_LOG_ROOT:-/dev/shm/two_phase_runs}"
TWO_PHASE_LOG_READ_DIR="${TWO_PHASE_LOG_READ_DIR:-/dev/shm/two_phase_log_read}"
mkdir -p "${TWO_PHASE_LOG_READ_DIR}"

TMP_DIR="${TMP_DIR:-${HOME_ROOT}/tmp}"
mkdir -p "${TMP_DIR}"
ROCKSDB_BIN="${ROCKSDB_BIN:-${HOME_ROOT}/kernel-exp/eval-rocksdb/rocksdb_bench}"
MODEL_DIR="${MODEL_DIR:-${SCRIPT_DIR}/models_69}"
ROCKSDB_TOOLS_PATH="${ROCKSDB_TOOLS_PATH:-${HOME_ROOT}/test_environment/rocksdb/tools}"
# 须存在下列文件（文件名与 PHASE1_NUM / PHASE2_NUM 一致）：
#   Phase1: keys_num_${PHASE1_NUM}_threads_1_dist_uniform_sort_random_tid_0.bin
# Phase2：键序文件与 rocksdb_bench 的 --key_distribution 一致。默认 zipfian + s055_shuf 键序。
#   默认 basename：keys_num_${PHASE2_NUM}_threads_1_dist_zipfian_s055_shuf_tid_0.bin
#   改回 Phase1 同款 uniform 示例：
#     export PHASE2_KEY_DISTRIBUTION=uniform
#     PHASE2_KEY_BASENAME=keys_num_${PHASE2_NUM}_threads_1_dist_uniform_sort_random_tid_0.bin
#   其它 zipfian 示例：PHASE2_KEY_DISTRIBUTION=zipfian
#     PHASE2_KEY_BASENAME=keys_num_100000000_threads_1_dist_zipfian_normal_tid_0.bin
#   也可用 PHASE2_KEY_FILE 指向任意路径。
KEY_ORDER_DIR="${KEY_ORDER_DIR:-${HOME_ROOT}/kernel-exp/key_orders/datasets_selected/datasets}"
PHASE1_NUM="${PHASE1_NUM:-50000000}"
PHASE2_NUM="${PHASE2_NUM:-100000000}"
PHASE2_KEY_ORDER_DIR="${PHASE2_KEY_ORDER_DIR:-${KEY_ORDER_DIR}}"
PHASE2_KEY_BASENAME="${PHASE2_KEY_BASENAME:-keys_num_${PHASE2_NUM}_threads_1_dist_zipfian_s055_shuf_tid_0.bin}"
PHASE2_KEY_FILE="${PHASE2_KEY_FILE:-${PHASE2_KEY_ORDER_DIR}/${PHASE2_KEY_BASENAME}}"
# Phase2 写入分布：须与 PHASE2_KEY_FILE 的生成分布一致（默认 zipfian，与 s055_shuf 键序一致）
PHASE2_KEY_DISTRIBUTION="${PHASE2_KEY_DISTRIBUTION:-zipfian}"
PHASE1_KEY_FILE="${PHASE1_KEY_FILE:-${KEY_ORDER_DIR}/keys_num_${PHASE1_NUM}_threads_1_dist_uniform_sort_random_tid_0.bin}"
VALUE_SIZE="${VALUE_SIZE:-800}"
# compaction_pri：不传则 rocksdb_bench 默认 kMinOverlappingRatio；显式设为 MOR=kMinOverlappingRatio
ROCKSDB_COMPACTION_PRI="${ROCKSDB_COMPACTION_PRI:-MOR}"

# 自定义 compaction：1=开启 CustomCompactionPicker；0=RocksDB 默认选 compaction
ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL=0
# trivial move 重写：1=开；0=关
ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL=0
# handle 策略：0=level-base，1=hash-base，2/no-fdp=全 level 单 handle(6)，
#   3 或 native / native-base = Optimized 档（L0–L3→MEDIUM，L4→LONG，≥L5→EXTREME；WAL 仍为 SHORT）
# 0=level-base（画 throughput 图时 kMin 只认 0）；若需 no-fdp 可 export ROCKSDB_HASH_HANDLE_VAL=2
ROCKSDB_HASH_HANDLE_VAL="${ROCKSDB_HASH_HANDLE_VAL:-0}"
# too-far 年龄阈值（秒，handle7–11，逗号分隔五数，顺序对应 L1–L5，不要求递增）：可选
#   export ROCKSDB_TOO_FAR_THRESHOLDS_SEC='15.11,23.99,42.66,80.00,42.29'
# 未设则 RocksDB 内默认 5,10,15,60,100；运行时会 echo 并在 LOG 打印生效值。

# 可选预设（与 plot_throughput_by_compaction_pri.py --handle-mode model-base 对齐）：
#   export TWO_PHASE_PRESET=model-base-kmin
# 然后执行本脚本 → HASH=0 + CUSTOM_COMPACTION=1 + TRIVIAL_MOVE_REWRITE=1 + compaction_pri=MOR(kMin)
#
# no-fdp + kRoundRobin（供 --handle-mode no-fdp 选真实 RR 曲线；rocksdb_bench 接受 RR/ROUNDROBIN）：
#   export TWO_PHASE_PRESET=nofdp-rr
# → HASH=2、CUSTOM_CC=0、TRIVIAL_RW=0、ROCKSDB_COMPACTION_PRI=RR
case "${TWO_PHASE_PRESET:-}" in
  model-base-kmin|model-base)
    ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL=1
    # 可在调用前 export ROCKSDB_TRIVIAL_MOVE_REWRITE=0 关闭 trivial move 重写（默认 1）
    ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL="${ROCKSDB_TRIVIAL_MOVE_REWRITE:-1}"
    if [ "${COMPACTION_PRI_LOCKED:-0}" -eq 0 ]; then
      ROCKSDB_COMPACTION_PRI=MOR
    fi
    ROCKSDB_HASH_HANDLE_VAL="${ROCKSDB_HASH_HANDLE_VAL:-0}"
    ;;
  nofdp-rr|nofdp-roundrobin)
    ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL=0
    ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL=0
    if [ "${COMPACTION_PRI_LOCKED:-0}" -eq 0 ]; then
      ROCKSDB_COMPACTION_PRI=RR
    fi
    ROCKSDB_HASH_HANDLE_VAL="${ROCKSDB_HASH_HANDLE_VAL:-2}"
    ;;
esac
# ---- tee 路径：按 baseline / p10|p25|p50|p60|p75|p90|p95 / nofdp / 其它 分目录；再按 compaction_pri 分子目录 ----
if [ -n "${TWO_PHASE_TEST_LOG_DIR:-}" ]; then
  _LOG_LEAF="${TWO_PHASE_TEST_LOG_DIR}"
else
  _pri_raw="${ROCKSDB_COMPACTION_PRI:-MOR}"
  case "${_pri_raw}" in
    MOR|MIN|kMinOverlappingRatio) PRI_BUCKET=MOR ;;
    BCS|kByCompensatedSize) PRI_BUCKET=BCS ;;
    OLSEQ|kOldestLargestSeqFirst) PRI_BUCKET=OLSEQ ;;
    OSSEQ|kOldestSmallestSeqFirst) PRI_BUCKET=OSSEQ ;;
    RR|ROUNDROBIN|kRoundRobin) PRI_BUCKET=RR ;;
    *) PRI_BUCKET="${_pri_raw}" ;;
  esac
  case "${TWO_PHASE_PRESET:-}" in
    nofdp-rr|nofdp-roundrobin)
      RUN_BUCKET=nofdp
      ;;
    *)
      if [ "${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}" = "0" ]; then
        RUN_BUCKET=baseline
      else
        _tf="${ROCKSDB_TOO_FAR_THRESHOLDS_SEC:-}"
        RUN_BUCKET=too_far_other
        case "${_tf}" in
          5.11,1.08,1.86,5.16,3.88|7.39,1.84,10.20,10.92,8.79|5.19,9.38,11.30,18.63,38.38|4.80,1.19,6.00,10.52,22.41|6.16,7.70,9.63,18.67,16.38)
            RUN_BUCKET=p10 ;;
          8.55,2.33,7.81,8.14,6.09|13.88,14.00,15.46,20.14,22.06|8.75,10.93,26.16,41.11,89.50|8.31,6.03,11.01,26.20,61.94|8.86,11.88,16.90,31.36,45.05)
            RUN_BUCKET=p25 ;;
          15.11,23.99,42.66,80.00,42.29|19.97,19.97,30.52,54.95,97.12|13.33,31.85,46.75,76.55,117.24|12.20,18.07,32.34,81.42,103.89|11.54,15.06,25.01,45.97,78.72)
            RUN_BUCKET=p50 ;;
          18.77,52.72,105.61,212.57,300.11|25.98,48.44,66.57,139.96,281.60|17.21,64.72,102.09,163.21,153.50|15.83,48.69,85.17,190.12,147.35|16.72,25.50,35.45,62.35,119.97)
            RUN_BUCKET=p75 ;;
          15.84,26.09,50.24,98.78,136.50|22.35,33.02,36.83,80.58,132.10|13.03,20.16,38.57,65.63,133.38|12.15,11.29,27.29,56.60,118.41|11.75,15.19,24.81,47.76,92.83)
            RUN_BUCKET=p60 ;;
          20.22,70.77,141.67,296.18,523.19|30.05,79.35,135.96,253.26,412.46|16.81,27.06,49.37,87.56,172.05|15.82,35.51,51.08,102.50,183.92|18.08,27.55,40.65,70.71,142.06)
            RUN_BUCKET=p90 ;;
          21.37,91.75,192.01,396.86,697.16|31.83,109.07,215.19,420.45,698.14|17.88,29.13,52.87,92.53,175.85|16.76,39.11,63.31,128.41,212.18|21.11,30.73,45.47,88.01,143.97)
            RUN_BUCKET=p95 ;;
        esac
      fi
      ;;
  esac
  _LOG_LEAF="${TWO_PHASE_TEST_LOG_ROOT}/${RUN_BUCKET}/${PRI_BUCKET}"
fi
TWO_PHASE_TEST_LOG_DIR="${_LOG_LEAF}"
mkdir -p "${_LOG_LEAF}"
TEST_LOG="${_LOG_LEAF}/test_two_phase_write_$(date +%Y%m%d_%H%M%S).log"


# 检测是否已有sudo权限
if [ "$EUID" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
    SUDO_CMD=""
else
    SUDO_CMD="sudo"
fi

mkdir -p "$(dirname "${TEST_LOG}")"
exec > >(tee -a "${TEST_LOG}") 2>&1

if [ -n "${TWO_PHASE_PRESET:-}" ]; then
  case "${TWO_PHASE_PRESET}" in
    model-base-kmin|model-base)
      echo "  TWO_PHASE_PRESET=${TWO_PHASE_PRESET}（已应用：CUSTOM_CC=1 TRIVIAL_RW=1 compaction_pri=${ROCKSDB_COMPACTION_PRI} HASH=${ROCKSDB_HASH_HANDLE_VAL}）"
      ;;
    nofdp-rr|nofdp-roundrobin)
      echo "  TWO_PHASE_PRESET=${TWO_PHASE_PRESET}（已应用：HASH=2 compaction_pri=${ROCKSDB_COMPACTION_PRI} CUSTOM_CC=0 TRIVIAL_RW=0）"
      ;;
    *)
      echo "  TWO_PHASE_PRESET=${TWO_PHASE_PRESET}"
      ;;
  esac
  echo ""
fi
if [ "${COMPACTION_PRI_LOCKED:-0}" -eq 1 ]; then
  echo "  （CLI 已指定 compaction_pri=${ROCKSDB_COMPACTION_PRI}，TWO_PHASE_PRESET 不会覆盖该项）"
  echo ""
fi

echo "================================================================"
echo "两阶段写入功能测试（Phase1 ${PHASE1_NUM} + Phase2 ${PHASE2_NUM}）"
echo "================================================================"
echo "测试日志: ${TEST_LOG}"
echo "数据库目录: ${DB_DIR}  (HOST_DB_DIR=${HOST_DB_DIR})"
echo "RocksDB 可执行文件: ${ROCKSDB_BIN}"
echo "密钥顺序目录 KEY_ORDER_DIR: ${KEY_ORDER_DIR}"
echo "  Phase1 数据集: ${PHASE1_KEY_FILE}"
echo "  Phase2 basename: ${PHASE2_KEY_BASENAME}"
echo "  Phase2 数据集: ${PHASE2_KEY_FILE}  (dir: ${PHASE2_KEY_ORDER_DIR})"
echo "  Phase2 key_distribution=${PHASE2_KEY_DISTRIBUTION}"
echo "  ROCKSDB_COMPACTION_PRI=${ROCKSDB_COMPACTION_PRI}"
echo "  VALUE_SIZE=${VALUE_SIZE}  (rocksdb_bench --value_size)"
echo "（Phase2 默认：zipfian + keys_num_${PHASE2_NUM}_threads_1_dist_zipfian_s055_shuf_tid_0.bin）"
echo "--- 同目录可选 100M uniform（Phase1 同款键序时需 uniform 分布）---"
ls -la "${PHASE2_KEY_ORDER_DIR}"/keys_num_100000000_threads_1_dist_uniform*_tid_0.bin 2>/dev/null || echo "（未列出 uniform；请生成 keys_num_${PHASE2_NUM}_threads_1_dist_uniform_sort_random_tid_0.bin 或检查 KEY_ORDER_DIR）"
echo "--- 同目录可选 100M zipfian 变体 ---"
ls -la "${PHASE2_KEY_ORDER_DIR}"/keys_num_100000000_threads_1_dist_zipfian*_tid_0.bin 2>/dev/null || echo "（未列出 zipfian）"
echo "================================================================"
echo ""
echo "----------------------------------------------------------------"
echo "RocksDB 功能开关（Phase1 / Phase2 传入 env 一致，供对照 LOG）"
echo "----------------------------------------------------------------"
echo "  ROCKSDB_ENABLE_PHASE2=1"
echo "  ROCKSDB_HASH_HANDLE=${ROCKSDB_HASH_HANDLE_VAL}  (0=level-base / 1=hash-base / 2=no-fdp / 3|native=native-base)"
echo "  ROCKSDB_ENABLE_CUSTOM_COMPACTION=${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}  ($([ "${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}" = "1" ] && echo 开 || echo 关))"
echo "  ROCKSDB_PHASE2_REGISTER_METADATA=1"
echo "  ROCKSDB_PHASE2_USE_BUFFER=0"
echo "  ROCKSDB_PHASE2_REWRITE=0"
echo "  ROCKSDB_COLLECT_FEATURES=0"
echo "  ROCKSDB_ML_PREDICT=0"
echo "  ROCKSDB_TRIVIAL_MOVE_REWRITE=${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}  ($([ "${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}" = "1" ] && echo 开 || echo 关)：trivial move 重写)"
echo "  ROCKSDB_ML_USE_PROCESS_POOL=0"
echo "  ROCKSDB_ML_PROCESS_POOL_SIZE=4"
echo "  ROCKSDB_ML_MODELS_PATH=${MODEL_DIR}"
echo "  ROCKSDB_TOOLS_PATH=${ROCKSDB_TOOLS_PATH}"
echo "  ROCKSDB_COMPACTION_PRI=${ROCKSDB_COMPACTION_PRI}"
if [ -n "${ROCKSDB_TOO_FAR_THRESHOLDS_SEC:-}" ]; then
  echo "  ROCKSDB_TOO_FAR_THRESHOLDS_SEC=${ROCKSDB_TOO_FAR_THRESHOLDS_SEC}  (handle7-11 秒，五数逗号分隔，不要求递增)"
else
  echo "  ROCKSDB_TOO_FAR_THRESHOLDS_SEC=(未设，C++ 默认 5,10,15,60,100)"
fi
if [ -n "${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE:-}" ]; then
  echo "  ROCKSDB_TOO_FAR_BUDGET_SCHEDULE=${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE}  (时间轮换 K/N；设则覆盖静态 ROCKSDB_TOO_FAR_BUDGET 的 allow/window)"
  echo "  ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC=${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC:-12}  (每档秒数，默认 12)"
else
  echo "  ROCKSDB_TOO_FAR_BUDGET_SCHEDULE=(未设，无时间轮换)"
fi
if [ "${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE:-}" = "1" ]; then
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE=1  (探针+按写入吞吐选 K/N；与 BUDGET_SCHEDULE 互斥，建议仅 Phase2 export)"
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_KN=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_KN:-5/10,6/10,7/10,8/10,9/10}"
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_SEC=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_SEC:-20}"
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_EXPLOIT_SEC=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_EXPLOIT_SEC:-180}"
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_MIN_BYTES=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_MIN_BYTES:-0}"
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SHRINK=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SHRINK:-0}  (1=下一轮探针从中间档起扫，两连同一胜者再往下扩一档)"
  if [ -n "${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_KN:-}" ]; then
    echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_KN=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_KN}  (临时：每轮强制该 K/N 胜出)"
  fi
  if [ -n "${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_GLOBAL_SLOT:-}" ]; then
    echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_GLOBAL_SLOT=${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_GLOBAL_SLOT}  (临时：强制 PROBE_KN 第 N 槽胜出，与 FORCE_WIN_KN 二选一)"
  fi
else
  echo "  ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE=(未设或≠1，关闭自适应 too-far budget)"
fi
echo "----------------------------------------------------------------"
echo "验证：跑完后在 ${TWO_PHASE_LOG_READ_DIR}/LOG_phase2_* 中搜"
echo "  TwoPhaseWriteManager initialized；若 CUSTOM_COMPACTION=1 还可搜 CustomCompactionPicker"
echo "  若 ADAPTIVE=1：stderr/LOG 搜 TooFarBudgetAdaptive（每轮探针结束打印胜者 K/N 与各档 bytes/s）"
echo "----------------------------------------------------------------"
echo ""

mkdir -p "$(dirname "${TEST_LOG}")" "${TMP_DIR}"
mkdir -p "${DB_DIR}"
chmod 755 "${DB_DIR}" 2>/dev/null || true
chown -R "${USER}:${USER}" "${DB_DIR}" 2>/dev/null || true
chmod 755 "${TMP_DIR}" 2>/dev/null || true
chown -R "${USER}:${USER}" "${TMP_DIR}" 2>/dev/null || true

echo "清理旧数据..."
if [ -d "${DB_DIR}" ] && [ "$(ls -A ${DB_DIR} 2>/dev/null)" ]; then
    if ls -la "${DB_DIR}" 2>/dev/null | grep -q "^.* root "; then
        ${SUDO_CMD} rm -rf "${DB_DIR}"/* 2>/dev/null || true
    else
        rm -rf "${DB_DIR}"/* 2>/dev/null || true
    fi
fi
echo "清理完成"
echo ""

[ ! -f "${ROCKSDB_BIN}" ] && echo "错误: RocksDB 可执行文件不存在: ${ROCKSDB_BIN}" && exit 1
mkdir -p "${KEY_ORDER_DIR}"
if [ ! -f "${PHASE1_KEY_FILE}" ]; then
  echo "错误: Phase1 数据集不存在（uniform, num=${PHASE1_NUM}）: ${PHASE1_KEY_FILE}"
  echo "请把 KEY_ORDER_DIR 改到包含 keys_num_${PHASE1_NUM}_threads_1_dist_uniform_sort_random_tid_0.bin 的目录，或生成/拷贝该文件。"
  exit 1
fi
if [ ! -f "${PHASE2_KEY_FILE}" ]; then
  echo "错误: Phase2 数据集不存在（${PHASE2_KEY_DISTRIBUTION}, num=${PHASE2_NUM}）: ${PHASE2_KEY_FILE}"
  echo "请确认该路径存在，或在 ${PHASE2_KEY_ORDER_DIR} 下放置默认 keys_num_${PHASE2_NUM}_threads_1_dist_zipfian_s055_shuf_tid_0.bin（zipfian）；改 uniform 时请同时设 PHASE2_KEY_DISTRIBUTION=uniform 与对应 uniform 的 PHASE2_KEY_BASENAME 或 PHASE2_KEY_FILE。"
  exit 1
fi

# ---------------------------------------------------------------------------
# Phase1: uniform（规模见 PHASE1_NUM）
# ---------------------------------------------------------------------------
echo "================================================================"
echo "测试1: Phase1 - ${PHASE1_NUM} uniform"
echo "================================================================"
echo "数据集: ${PHASE1_KEY_FILE}"
echo ""

# ROCKSDB_ENABLE_PHASE2=1 时必须设 ROCKSDB_HASH_HANDLE：0/1/2|no-fdp/3|native|native-base（见脚本头部注释）
export ROCKSDB_ENABLE_PHASE2=1
export ROCKSDB_PHASE2_USE_BUFFER=0
export ROCKSDB_PHASE2_REWRITE=0
export ROCKSDB_COLLECT_FEATURES=0
export ROCKSDB_ML_PREDICT=0
export ROCKSDB_ENABLE_CUSTOM_COMPACTION="${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}"
export ROCKSDB_HASH_HANDLE="${ROCKSDB_HASH_HANDLE_VAL}"
export ROCKSDB_PHASE2_REGISTER_METADATA=1
export ROCKSDB_TRIVIAL_MOVE_REWRITE="${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}"
export ROCKSDB_ML_MODELS_PATH="${MODEL_DIR}"
export ROCKSDB_TOOLS_PATH="${ROCKSDB_TOOLS_PATH}"
export ROCKSDB_ML_USE_PROCESS_POOL=0
export ROCKSDB_ML_PROCESS_POOL_SIZE=4
export ROCKSDB_COMPACTION_PRI="${ROCKSDB_COMPACTION_PRI}"

env \
    ROCKSDB_ENABLE_PHASE2=1 \
    ROCKSDB_PHASE2_USE_BUFFER=0 \
    ROCKSDB_PHASE2_REWRITE=0 \
    ROCKSDB_COLLECT_FEATURES=0 \
    ROCKSDB_ML_PREDICT=0 \
    ROCKSDB_ENABLE_CUSTOM_COMPACTION="${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}" \
    ROCKSDB_HASH_HANDLE="${ROCKSDB_HASH_HANDLE_VAL}" \
    ROCKSDB_PHASE2_REGISTER_METADATA=1 \
    ROCKSDB_TRIVIAL_MOVE_REWRITE="${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}" \
    ROCKSDB_ML_MODELS_PATH="${MODEL_DIR}" \
    ROCKSDB_TOOLS_PATH="${ROCKSDB_TOOLS_PATH}" \
    ROCKSDB_ML_USE_PROCESS_POOL=0 \
    ROCKSDB_ML_PROCESS_POOL_SIZE=4 \
    ROCKSDB_COMPACTION_PRI="${ROCKSDB_COMPACTION_PRI}" \
    ROCKSDB_TOO_FAR_THRESHOLDS_SEC="${ROCKSDB_TOO_FAR_THRESHOLDS_SEC:-}" \
    ROCKSDB_TOO_FAR_BUDGET_SCHEDULE="${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE:-}" \
    ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC="${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC:-}" \
    ${ROCKSDB_BIN} \
    --worker_threads=1 \
    --db1_path="${DB_DIR}" \
    --num="${PHASE1_NUM}" \
    --value_size="${VALUE_SIZE}" \
    --batch=10000 \
    --key_distribution=uniform \
    --key_sort=random \
    --key_order_dir="${KEY_ORDER_DIR}" \
    --key_file_path="${PHASE1_KEY_FILE}"

echo ""
echo "Phase1 完成（${PHASE1_NUM} keys）"
echo ""

sleep 1
[ -f "${ROCKSDB_LOG}" ] && chmod 644 "${ROCKSDB_LOG}" 2>/dev/null && chown "${USER}:${USER}" "${ROCKSDB_LOG}" 2>/dev/null || true

LOG_READ_DIR="${TWO_PHASE_LOG_READ_DIR}"
mkdir -p "${LOG_READ_DIR}"
if [ -f "${ROCKSDB_LOG}" ] && [ -r "${ROCKSDB_LOG}" ]; then
    PHASE1_LOG_COPY="${LOG_READ_DIR}/LOG_phase1_$(date +%Y%m%d_%H%M%S)"
    cp "${ROCKSDB_LOG}" "${PHASE1_LOG_COPY}"
    echo "  Phase1 LOG 已保存: ${PHASE1_LOG_COPY}"
fi
echo ""

# ---------------------------------------------------------------------------
# Phase2: zipfian 或 uniform（规模见 PHASE2_NUM；分布见 PHASE2_KEY_DISTRIBUTION，须与键序文件一致）
# ---------------------------------------------------------------------------
echo "================================================================"
echo "测试2: Phase2 - ${PHASE2_NUM} ${PHASE2_KEY_DISTRIBUTION}"
echo "================================================================"
echo "数据集: ${PHASE2_KEY_FILE}"
echo ""

env \
    ROCKSDB_ENABLE_PHASE2=1 \
    ROCKSDB_PHASE2_USE_BUFFER=0 \
    ROCKSDB_PHASE2_REWRITE=0 \
    ROCKSDB_COLLECT_FEATURES=0 \
    ROCKSDB_ML_PREDICT=0 \
    ROCKSDB_ENABLE_CUSTOM_COMPACTION="${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}" \
    ROCKSDB_HASH_HANDLE="${ROCKSDB_HASH_HANDLE_VAL}" \
    ROCKSDB_PHASE2_REGISTER_METADATA=1 \
    ROCKSDB_TRIVIAL_MOVE_REWRITE="${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}" \
    ROCKSDB_ML_MODELS_PATH="${MODEL_DIR}" \
    ROCKSDB_TOOLS_PATH="${ROCKSDB_TOOLS_PATH}" \
    ROCKSDB_ML_USE_PROCESS_POOL=0 \
    ROCKSDB_ML_PROCESS_POOL_SIZE=4 \
    ROCKSDB_COMPACTION_PRI="${ROCKSDB_COMPACTION_PRI}" \
    ROCKSDB_TOO_FAR_THRESHOLDS_SEC="${ROCKSDB_TOO_FAR_THRESHOLDS_SEC:-}" \
    ROCKSDB_TOO_FAR_BUDGET="${ROCKSDB_TOO_FAR_BUDGET:-}" \
    ROCKSDB_TOO_FAR_BUDGET_SCHEDULE="${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE:-}" \
    ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC="${ROCKSDB_TOO_FAR_BUDGET_SCHEDULE_INTERVAL_SEC:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_KN="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_KN:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_SEC="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_SEC:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_EXPLOIT_SEC="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_EXPLOIT_SEC:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_MIN_BYTES="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_MIN_BYTES:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SHRINK="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SHRINK:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_KN="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_KN:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_GLOBAL_SLOT="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FORCE_WIN_GLOBAL_SLOT:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_ADVANCE="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_ADVANCE:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_COMPACTIONS="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_SLOT_COMPACTIONS:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_METRIC="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_PROBE_METRIC:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_STATS_FILE="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_STATS_FILE:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_NVME="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_NVME:-}" \
    ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_FROM_DB_PATH="${ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE_FDP_FROM_DB_PATH:-}" \
    ${ROCKSDB_BIN} \
    --worker_threads=1 \
    --db1_path="${DB_DIR}" \
    --num="${PHASE2_NUM}" \
    --value_size="${VALUE_SIZE}" \
    --batch=10000 \
    --key_distribution="${PHASE2_KEY_DISTRIBUTION}" \
    --key_sort=random \
    --key_order_dir="${PHASE2_KEY_ORDER_DIR}" \
    --key_file_path="${PHASE2_KEY_FILE}"

echo ""
echo "Phase2 完成（${PHASE2_NUM} keys）"
echo ""

sleep 1
[ -f "${ROCKSDB_LOG}" ] && chmod 644 "${ROCKSDB_LOG}" 2>/dev/null && chown "${USER}:${USER}" "${ROCKSDB_LOG}" 2>/dev/null || true

if [ -f "${ROCKSDB_LOG}" ] && [ -r "${ROCKSDB_LOG}" ]; then
    PHASE2_LOG_COPY="${LOG_READ_DIR}/LOG_phase2_$(date +%Y%m%d_%H%M%S)"
    cp "${ROCKSDB_LOG}" "${PHASE2_LOG_COPY}"
    echo "  Phase2 LOG 已保存: ${PHASE2_LOG_COPY}"
fi
echo ""

echo "================================================================"
echo "测试完成"
echo "  运行日志: ${TEST_LOG}"
echo "  Phase1 LOG: 见上方保存路径（${TWO_PHASE_LOG_READ_DIR}/LOG_phase1_*）"
echo "  Phase2 LOG: 见上方保存路径（${TWO_PHASE_LOG_READ_DIR}/LOG_phase2_*）"
echo "  当前 RocksDB LOG: ${ROCKSDB_LOG}"
echo "  本次 ROCKSDB_ENABLE_CUSTOM_COMPACTION=${ROCKSDB_ENABLE_CUSTOM_COMPACTION_VAL}"
echo "  本次 ROCKSDB_TRIVIAL_MOVE_REWRITE=${ROCKSDB_TRIVIAL_MOVE_REWRITE_VAL}"
echo "  本次 db=${DB_DIR}"
echo "================================================================"
