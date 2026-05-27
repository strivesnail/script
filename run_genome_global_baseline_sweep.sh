#!/usr/bin/env bash
# genome combined 150M：全局 block trace 两套（zipf s=2.5 n=1 / uniform n=1），
# 各跑 MOR BCS OLSEQ OSSEQ RR 真 baseline（CUSTOM_CC=0）。
#
# 用法:
#   bash /home/usr/test_environment/workplace/run_genome_global_baseline_sweep.sh
#
# 可选:
#   WORKLOAD_LIST="zipf_global_n1" bash ...    # 只跑 zipf
#   PRI_LIST="MOR BCS" bash ...
#   VALUE_SIZE=500 bash ...                    # 默认 500
#   SKIP_DB_CLEANUP=1 bash ...

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN="${SCRIPT_DIR}/test_two_phase_write_small.sh"
HOST_DB_DIR="${HOST_DB_DIR:-/home/usr/fdp-ssd/db1}"

# shellcheck disable=SC2206
PRI_LIST=( ${PRI_LIST:-MOR BCS OLSEQ OSSEQ RR} )
# shellcheck disable=SC2206
WORKLOAD_LIST=( ${WORKLOAD_LIST:-zipf_global_n1 uniform_global_n1} )

export PHASE1_NUM="${PHASE1_NUM:-50000000}"
export PHASE2_NUM="${PHASE2_NUM:-100000000}"
export PHASE2_KEY_DISTRIBUTION="${PHASE2_KEY_DISTRIBUTION:-uniform}"
export VALUE_SIZE="${VALUE_SIZE:-500}"
export HOME_ROOT="${HOME_ROOT:-/home/usr}"

LOG_ROOT_BASE="${LOG_ROOT_BASE:-/dev/shm/two_phase_runs_genome_global}"
LOG_READ_BASE="${LOG_READ_BASE:-/dev/shm/two_phase_log_read_genome_global}"

cleanup_db1() {
  local db="${HOST_DB_DIR}"
  if [ "${SKIP_DB_CLEANUP:-0}" = "1" ]; then
    echo "  [cleanup] 跳过（SKIP_DB_CLEANUP=1）"
    return 0
  fi
  echo "  [cleanup] 清空 db: ${db}"
  if [ ! -d "${db}" ]; then
    mkdir -p "${db}"
    return 0
  fi
  if ls -la "${db}" 2>/dev/null | grep -q "^.* root "; then
    echo "  [WARN] ${db} 含 root 属主文件，请 sudo rm -rf ${db}/* 后重试"
    return 1
  fi
  rm -rf "${db}"/* 2>/dev/null || true
  mkdir -p "${db}"
}

setup_workload() {
  local wl="$1"
  case "${wl}" in
    zipf_global_n1)
      export PHASE1_KEY_FILE="/dev/shm/genome_phase1_zipf_global_n1_50M.bin"
      export PHASE2_KEY_FILE="/dev/shm/genome_phase2_zipf_global_n1_100M.bin"
      ;;
    uniform_global_n1)
      export PHASE1_KEY_FILE="/dev/shm/genome_phase1_uniform_global_n1_50M.bin"
      export PHASE2_KEY_FILE="/dev/shm/genome_phase2_uniform_global_n1_100M.bin"
      ;;
    *)
      echo "错误: 未知 workload=${wl}" >&2
      exit 1
      ;;
  esac
}

verify_bins() {
  for wl in "${WORKLOAD_LIST[@]}"; do
    setup_workload "${wl}"
    for f in "${PHASE1_KEY_FILE}" "${PHASE2_KEY_FILE}"; do
      if [ ! -f "${f}" ]; then
        echo "错误: 缺少键序文件: ${f}" >&2
        echo "  zipf: build_block_zipfian_trace.py + --phase1-out/--phase2-out" >&2
        echo "  uniform: build_block_uniform_same_keys_two_phase.py --block-size 1" >&2
        exit 1
      fi
    done
  done
}

run_one() {
  local wl="$1"
  local pri="$2"
  setup_workload "${wl}"
  export TWO_PHASE_TEST_LOG_ROOT="${LOG_ROOT_BASE}_${wl}_vs${VALUE_SIZE}"
  export TWO_PHASE_LOG_READ_DIR="${LOG_READ_BASE}_${wl}_vs${VALUE_SIZE}_${pri}"

  echo ""
  echo "================================================================"
  echo " workload=${wl}  pri=${pri}  VALUE_SIZE=${VALUE_SIZE}"
  echo " P1=${PHASE1_KEY_FILE}"
  echo " P2=${PHASE2_KEY_FILE}"
  echo " log: ${TWO_PHASE_TEST_LOG_ROOT}/baseline/${pri}/"
  echo " $(date '+%Y-%m-%d %H:%M:%S')"
  echo "================================================================"

  env -u TWO_PHASE_PRESET \
    -u ROCKSDB_TOO_FAR_THRESHOLDS_SEC \
    -u ROCKSDB_TOO_FAR_BUDGET \
    -u ROCKSDB_TOO_FAR_BUDGET_ADAPTIVE \
    -u ROCKSDB_TOO_FAR_BUDGET_SCHEDULE \
    bash "${MAIN}" --compaction-pri "${pri}"

  cleanup_db1
}

main() {
  echo "genome global-block baseline sweep"
  echo "  PRI_LIST=${PRI_LIST[*]}"
  echo "  WORKLOAD_LIST=${WORKLOAD_LIST[*]}"
  echo "  PHASE2_KEY_DISTRIBUTION=${PHASE2_KEY_DISTRIBUTION}"
  echo "  VALUE_SIZE=${VALUE_SIZE}"
  echo ""

  verify_bins

  local total=$(( ${#WORKLOAD_LIST[@]} * ${#PRI_LIST[@]} ))
  local n=0
  for wl in "${WORKLOAD_LIST[@]}"; do
    for pri in "${PRI_LIST[@]}"; do
      n=$((n + 1))
      echo ""
      echo "################################################################"
      echo "# [${n}/${total}] ${wl} / ${pri}"
      echo "################################################################"
      run_one "${wl}" "${pri}"
    done
  done

  echo ""
  echo "全部完成。日志: ${LOG_ROOT_BASE}_<workload>_vs${VALUE_SIZE}/baseline/<PRI>/"
}

main "$@"
