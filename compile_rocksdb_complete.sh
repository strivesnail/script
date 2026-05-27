#!/bin/bash
# 完整的 RocksDB 编译脚本
# 包含编译 librocksdb.a 和 rocksdb_bench（不编译任何 RocksDB 插件）
#
# 使用方法（在 scripts_for_other_machine 目录）:
#   ./compile_rocksdb_complete.sh
# 或:
#   ROCKSDB_DIR=/path/to/rocksdb ROCKSDB_BENCH_DIR=./eval-rocksdb ./compile_rocksdb_complete.sh
#
# 注意：确保依赖已安装（gflags, uring, tbb, python3, zstd, snappy 等）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROCKSDB_DIR="${ROCKSDB_DIR:-/home/usr/test_environment/rocksdb}"
ROCKSDB_BENCH_DIR="${ROCKSDB_BENCH_DIR:-${SCRIPT_DIR}/eval-rocksdb}"
ROCKSDB_BENCH_BIN="${ROCKSDB_BENCH_DIR}/rocksdb_bench"

export ROCKSDB_PLUGINS=""

# Python 配置
PYTHON_CFLAGS=$(python3-config --cflags 2>/dev/null || echo "-I/usr/include/python3.10")
PYTHON_LDFLAGS=$(python3-config --ldflags --embed 2>/dev/null || echo "-lpython3.10")

echo "================================================================"
echo "RocksDB 完整编译脚本"
echo "================================================================"
echo "RocksDB 源码目录: ${ROCKSDB_DIR}"
echo "rocksdb_bench 目录: ${ROCKSDB_BENCH_DIR}"
echo "ROCKSDB_PLUGINS:    (empty, no plugins)"
echo "================================================================"
echo ""

# 检查目录是否存在
if [ ! -d "${ROCKSDB_DIR}" ]; then
    echo "❌ 错误: RocksDB 源码目录不存在: ${ROCKSDB_DIR}"
    exit 1
fi

if [ ! -d "${ROCKSDB_BENCH_DIR}" ]; then
    echo "❌ 错误: rocksdb_bench 目录不存在: ${ROCKSDB_BENCH_DIR}"
    exit 1
fi

# 步骤 1: 编译 librocksdb.a
echo "================================================================"
echo "步骤 1: 编译 librocksdb.a"
echo "================================================================"
cd "${ROCKSDB_DIR}"

echo "检查编译配置..."
if [ ! -f "src.mk" ]; then
    echo "❌ 错误: src.mk 不存在"
    exit 1
fi

echo "设置编译环境变量..."
export ROCKSDB_ML_PREDICT_PYTHON=1
export EXTRA_CXXFLAGS="-DROCKSDB_ML_PREDICT_PYTHON ${PYTHON_CFLAGS}"
export EXTRA_LDFLAGS="${PYTHON_LDFLAGS}"
export USE_RTTI=1
echo "  ✅ ROCKSDB_ML_PREDICT_PYTHON=${ROCKSDB_ML_PREDICT_PYTHON}"
echo "  ✅ EXTRA_CXXFLAGS: ${EXTRA_CXXFLAGS}"
echo "  ✅ EXTRA_LDFLAGS: ${EXTRA_LDFLAGS}"
echo "  ✅ USE_RTTI=${USE_RTTI}"

echo "清理旧对象文件（避免 DEBUG 与 release 混用导致 SyncPoint 等未定义引用）..."
make -j$(nproc) clean 2>&1 | tail -5
echo "开始编译 librocksdb.a（ROCKSDB_PLUGINS='${ROCKSDB_PLUGINS:-}'）..."
make -j"$(nproc)" USE_RTTI=1 ROCKSDB_PLUGINS="${ROCKSDB_PLUGINS}" static_lib 2>&1 | tee /tmp/rocksdb_compile.log | tail -20

if [ ! -f "librocksdb.a" ]; then
    echo "❌ 错误: 编译失败，librocksdb.a 不存在"
    exit 1
fi

echo "✅ librocksdb.a 编译成功"
ls -lh librocksdb.a | awk '{print "   大小: " $5 ", 修改时间: " $6 " " $7 " " $8}'
echo ""

# custom_compaction_pri_manager.cc 已加入 src.mk，由 make static_lib 一并编译，此处无需单独编译
echo ""

# 步骤 2: 编译 rocksdb_bench
echo "================================================================"
echo "步骤 2: 编译 rocksdb_bench"
echo "================================================================"
cd "${ROCKSDB_BENCH_DIR}"

echo "检查源文件..."
if [ ! -f "rocksdb_bench.cpp" ]; then
    echo "❌ 错误: rocksdb_bench.cpp 不存在"
    exit 1
fi

echo "删除旧的 rocksdb_bench（如果存在）..."
rm -f rocksdb_bench

echo "开始编译 rocksdb_bench..."
echo "使用编译参数："
echo "  - 标准: C++20"
echo "  - 包含目录: ${ROCKSDB_DIR}/include"
echo "  - 库目录: ${ROCKSDB_DIR}"
echo "  - 链接库: librocksdb.a, pthread, gflags, uring, tbb, python3"
echo ""

ROCKSDB_BENCH_COMPILE_LOG=/tmp/rocksdb_bench_compile.log
{
  echo "=== rocksdb_bench compile line ==="
  # shellcheck disable=SC2086
  echo g++ -std=c++20 -O2 -g -I"${ROCKSDB_DIR}/include" "${PYTHON_CFLAGS}" rocksdb_bench.cpp \
    "${ROCKSDB_DIR}/librocksdb.a" \
    -lgflags -lpthread -luring -ltbb -lzstd -lsnappy -lz -lbz2 -llz4 -ldl "${PYTHON_LDFLAGS}" -o rocksdb_bench
  echo ""
} > "${ROCKSDB_BENCH_COMPILE_LOG}"

g++ -std=c++20 \
    -O2 \
    -g \
    -I"${ROCKSDB_DIR}/include" \
    ${PYTHON_CFLAGS} \
    rocksdb_bench.cpp \
    "${ROCKSDB_DIR}/librocksdb.a" \
    -lgflags \
    -lpthread \
    -luring \
    -ltbb \
    -lzstd \
    -lsnappy \
    -lz \
    -lbz2 \
    -llz4 \
    -ldl \
    ${PYTHON_LDFLAGS} \
    -o rocksdb_bench \
    2>&1 | tee -a "${ROCKSDB_BENCH_COMPILE_LOG}" | tail -20

if [ ! -f "rocksdb_bench" ]; then
    echo "❌ 错误: 编译失败，rocksdb_bench 不存在"
    echo "查看完整日志: /tmp/rocksdb_bench_compile.log"
    if grep -q 'cannot find -l' /tmp/rocksdb_bench_compile.log 2>/dev/null; then
        echo "提示: 检查缺失的 -l… 对应的 dev 包（gflags、tbb、uring、zstd 等）。"
    fi
    exit 1
fi

echo "✅ rocksdb_bench 编译成功"
ls -lh rocksdb_bench | awk '{print "   大小: " $5 ", 修改时间: " $6 " " $7 " " $8}'
echo ""

# 步骤 3: 验证编译结果
echo "================================================================"
echo "步骤 3: 验证编译结果"
echo "================================================================"

echo "检查文件链接..."
if ldd "${ROCKSDB_BENCH_BIN}" 2>/dev/null | grep -q rocksdb; then
    echo "⚠️  警告: rocksdb_bench 动态链接到系统的 rocksdb 库"
    echo "   这可能导致使用旧版本的代码"
    ldd "${ROCKSDB_BENCH_BIN}" 2>/dev/null | grep rocksdb || true
else
    echo "✅ rocksdb_bench 静态链接（或未找到动态库）"
fi

echo ""
echo "检查编译时间..."
ROCKSDB_LIB_TIME=$(stat -c %Y "${ROCKSDB_DIR}/librocksdb.a" 2>/dev/null || echo 0)
ROCKSDB_BENCH_TIME=$(stat -c %Y "${ROCKSDB_BENCH_BIN}" 2>/dev/null || echo 0)

if [ "${ROCKSDB_BENCH_TIME}" -lt "${ROCKSDB_LIB_TIME}" ]; then
    echo "⚠️  警告: rocksdb_bench 的修改时间早于 librocksdb.a"
    echo "   可能需要重新编译"
else
    echo "✅ rocksdb_bench 的修改时间晚于或等于 librocksdb.a"
fi

echo ""
echo "================================================================"
echo "编译完成！"
echo "================================================================"
echo "librocksdb.a:    ${ROCKSDB_DIR}/librocksdb.a"
echo "rocksdb_bench:   ${ROCKSDB_BENCH_BIN}"
echo ""
echo "编译日志："
echo "  - RocksDB 库: /tmp/rocksdb_compile.log"
echo "  - rocksdb_bench: /tmp/rocksdb_bench_compile.log"
echo ""
echo "运行实验: export ROCKSDB_BIN=${ROCKSDB_BENCH_BIN}"
echo "================================================================"
