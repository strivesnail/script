#!/bin/bash
# 连续运行多次两阶段写入测试，每次保存 LOG（含 69 维特征）到独立文件夹，然后删除 db1 释放空间
# 用法: bash run_multiple_save_logs.sh [运行次数] [-- test_two_phase_write_small.sh 的额外参数...]
# 示例:
#   bash run_multiple_save_logs.sh 5
#   bash run_multiple_save_logs.sh 3 --compaction-pri RR
#   bash run_multiple_save_logs.sh 2 -p OLSEQ

set -euo pipefail

SCRIPT_DIR="/home/usr/test_environment/workplace"
TWO_PHASE_TEST_LOG_ROOT="${TWO_PHASE_TEST_LOG_ROOT:-/dev/shm/two_phase_runs}"
TWO_PHASE_LOG_READ_DIR="${TWO_PHASE_LOG_READ_DIR:-/dev/shm/two_phase_log_read}"
DB_DIR="/home/usr/fdp-ssd/db1"
ROCKSDB_LOG="${DB_DIR}/LOG"
TEST_SCRIPT="${SCRIPT_DIR}/test_two_phase_write_small.sh"
SAVE_BASE_DIR="${SAVE_BASE_DIR:-/dev/shm/two_phase_features_runs}"

NUM_RUNS="${1:-3}"  # 默认运行 3 次
[ $# -ge 1 ] && shift

# 检测 sudo（与 test_two_phase_write_small.sh 一致）
if [ "$EUID" -eq 0 ] || [ -n "${SUDO_USER:-}" ]; then
    SUDO_CMD=""
else
    SUDO_CMD="sudo"
fi

[ ! -f "${TEST_SCRIPT}" ] && echo "错误: 测试脚本不存在: ${TEST_SCRIPT}" && exit 1

mkdir -p "${SAVE_BASE_DIR}"
echo "================================================================"
echo "多次运行并保存特征 LOG"
echo "================================================================"
echo "运行次数: ${NUM_RUNS}"
echo "保存目录: ${SAVE_BASE_DIR}"
echo "数据库目录: ${DB_DIR}"
echo "传给 test_two_phase_write_small.sh 的额外参数: ${*:-（无）}"
echo "================================================================"
echo ""

for i in $(seq 1 "${NUM_RUNS}"); do
    RUN_DIR="${SAVE_BASE_DIR}/run_$(printf '%03d' "${i}")"
    mkdir -p "${RUN_DIR}"
    
    echo "================================================================"
    echo "第 ${i}/${NUM_RUNS} 次运行 - $(date '+%Y-%m-%d %H:%M:%S')"
    echo "================================================================"
    
    # 1. 运行测试
    if ! bash "${TEST_SCRIPT}" "$@"; then
        echo "错误: 第 ${i} 次运行失败，已停止"
        exit 1
    fi
    
    # 2. 保存 LOG 到本次运行目录（必须在删除 db1 之前！）
    if [ -f "${ROCKSDB_LOG}" ] && [ -r "${ROCKSDB_LOG}" ]; then
        cp "${ROCKSDB_LOG}" "${RUN_DIR}/LOG"
        echo "  LOG 已保存: ${RUN_DIR}/LOG"
        
        # 同时复制 log_read 中的 Phase1/Phase2 分割版本（若存在）
        LATEST_PHASE1=$(ls -t "${TWO_PHASE_LOG_READ_DIR}"/LOG_phase1_* 2>/dev/null | head -1)
        LATEST_PHASE2=$(ls -t "${TWO_PHASE_LOG_READ_DIR}"/LOG_phase2_* 2>/dev/null | head -1)
        [ -n "${LATEST_PHASE1}" ] && cp "${LATEST_PHASE1}" "${RUN_DIR}/" && echo "  Phase1 LOG 已保存: ${RUN_DIR}/$(basename "${LATEST_PHASE1}")"
        [ -n "${LATEST_PHASE2}" ] && cp "${LATEST_PHASE2}" "${RUN_DIR}/" && echo "  Phase2 LOG 已保存: ${RUN_DIR}/$(basename "${LATEST_PHASE2}")"
    else
        echo "  警告: RocksDB LOG 不存在或不可读: ${ROCKSDB_LOG}"
    fi
    
    # 3. 复制测试运行日志（含 rocksdb_bench 输出）
    LATEST_TEST_LOG=$(find "${TWO_PHASE_TEST_LOG_ROOT}" -name "test_two_phase_write_*.log" -type f -printf "%T@ %p\n" 2>/dev/null | sort -rn | head -1 | awk '{print $2}')
    if [ -n "${LATEST_TEST_LOG}" ]; then
        cp "${LATEST_TEST_LOG}" "${RUN_DIR}/test_run.log"
        echo "  测试日志已保存: ${RUN_DIR}/test_run.log"
    fi
    
    # 4. 删除 db1 释放空间（LOG 已保存完毕）
    echo "  正在删除 db1 释放空间..."
    if [ -d "${DB_DIR}" ]; then
        if ls -la "${DB_DIR}" 2>/dev/null | grep -q "^.* root "; then
            ${SUDO_CMD} rm -rf "${DB_DIR}"/* 2>/dev/null || true
        else
            rm -rf "${DB_DIR}"/* 2>/dev/null || true
        fi
        mkdir -p "${DB_DIR}"
        chmod 755 "${DB_DIR}" 2>/dev/null || true
        chown "${USER}:${USER}" "${DB_DIR}" 2>/dev/null || true
        echo "  db1 已清理"
    fi
    
    echo ""
done

echo "================================================================"
echo "全部完成"
echo "  共运行 ${NUM_RUNS} 次"
echo "  特征 LOG 保存在: ${SAVE_BASE_DIR}"
echo "  每次运行目录: run_001/, run_002/, ..."
echo "  每目录含: LOG（完整）, LOG_phase2_*（Phase2 特征）, test_run.log"
echo "================================================================"
