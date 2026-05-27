#!/bin/bash
# 在新机器上编译 RocksDB（model 分支）+ rocksdb_bench 的一键脚本
# 用法（在 scripts_for_other_machine 目录）:
#   ROCKSDB_DIR=/path/to/rocksdb bash compile_all.sh
# 可选: EVAL_ROCKSDB_DIR=./eval-rocksdb  SKIP_ROCKSDB_BUILD=1

set -euo pipefail

SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROCKSDB_DIR="${ROCKSDB_DIR:-/home/usr/test_environment/rocksdb}"
EVAL_ROCKSDB_DIR="${EVAL_ROCKSDB_DIR:-${SCRIPT_ROOT}/eval-rocksdb}"
SKIP_ROCKSDB_BUILD="${SKIP_ROCKSDB_BUILD:-0}"

echo "================================================================"
echo "编译 RocksDB 实验环境"
echo "  ROCKSDB_DIR=$ROCKSDB_DIR"
echo "  EVAL_ROCKSDB_DIR=$EVAL_ROCKSDB_DIR"
echo "================================================================"
echo ""

echo "1. 检查系统依赖..."
MISSING_DEPS=0

check_dep() {
    if command -v "$1" &>/dev/null; then
        echo "  ✓ $1 已安装"
    else
        echo "  ✗ $1 未安装"
        MISSING_DEPS=1
    fi
}

check_dep g++
check_dep make
check_dep pkg-config
check_dep python3

if pkg-config --exists gflags 2>/dev/null; then
    echo "  ✓ gflags 已安装"
else
    echo "  ✗ gflags 未安装 (需要: libgflags-dev)"
    MISSING_DEPS=1
fi

if pkg-config --exists tbb 2>/dev/null; then
    echo "  ✓ tbb 已安装"
else
    echo "  ✗ tbb 未安装 (需要: libtbb-dev)"
    MISSING_DEPS=1
fi

if pkg-config --exists liburing 2>/dev/null; then
    echo "  ✓ liburing 已安装"
else
    echo "  ✗ liburing 未安装 (需要: liburing-dev)"
    MISSING_DEPS=1
fi

if [ "$MISSING_DEPS" -eq 1 ]; then
    echo ""
    echo "⚠ 警告: 有依赖未安装"
    echo "  Ubuntu/Debian: sudo apt-get install -y build-essential g++ make libgflags-dev libtbb-dev liburing-dev python3-dev zlib1g-dev libbz2-dev libsnappy-dev libzstd-dev liblz4-dev pkg-config"
    if [ -t 0 ]; then
        read -r -p "是否继续编译？(y/n) " REPLY
        echo
        if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
            exit 1
        fi
    else
        echo "  非交互终端，继续..."
    fi
fi

echo ""
echo "2. 检查目录..."
if [ ! -d "$ROCKSDB_DIR" ]; then
    echo "✗ 错误: ROCKSDB_DIR 不存在: $ROCKSDB_DIR"
    echo "  请先 git clone 并 checkout model 分支，或设置 ROCKSDB_DIR"
    exit 1
fi
echo "  ✓ ROCKSDB_DIR 存在"

if [ ! -d "$EVAL_ROCKSDB_DIR" ]; then
    echo "✗ 错误: EVAL_ROCKSDB_DIR 不存在: $EVAL_ROCKSDB_DIR"
    exit 1
fi
echo "  ✓ EVAL_ROCKSDB_DIR 存在"

rocksdb_lib() {
    [ -f "$ROCKSDB_DIR/librocksdb.a" ] && return 0
    [ -f "$ROCKSDB_DIR/build/librocksdb.a" ] && return 0
    return 1
}

if [ "$SKIP_ROCKSDB_BUILD" != "1" ]; then
    echo ""
    echo "3. 编译 RocksDB..."
    cd "$ROCKSDB_DIR"

    if [ ! -f "Makefile" ]; then
        echo "✗ 错误: $ROCKSDB_DIR/Makefile 不存在"
        exit 1
    fi

    if rocksdb_lib; then
        echo "  发现已有 librocksdb.a，跳过 make（设 SKIP_ROCKSDB_BUILD=0 且先 rm 库可强制重编）"
    else
        echo "  开始编译 static_lib（约 10–30 分钟）..."
        make -j"$(nproc)" static_lib
    fi

    if ! rocksdb_lib; then
        echo "✗ RocksDB 编译失败：未找到 librocksdb.a"
        exit 1
    fi

    if [ -f "$ROCKSDB_DIR/librocksdb.a" ]; then
        ROCKSDB_SIZE=$(du -h "$ROCKSDB_DIR/librocksdb.a" | cut -f1)
    else
        ROCKSDB_SIZE=$(du -h "$ROCKSDB_DIR/build/librocksdb.a" | cut -f1)
    fi
    echo "  ✓ RocksDB 编译成功 (librocksdb.a: $ROCKSDB_SIZE)"
else
    echo ""
    echo "3. 跳过 RocksDB 编译 (SKIP_ROCKSDB_BUILD=1)"
    if ! rocksdb_lib; then
        echo "✗ 未找到 librocksdb.a，请先编译或取消 SKIP_ROCKSDB_BUILD"
        exit 1
    fi
fi

echo ""
echo "4. 编译 rocksdb_bench..."
cd "$EVAL_ROCKSDB_DIR"

if [ ! -f "rocksdb_bench.cpp" ] || [ ! -f "compile.sh" ]; then
    echo "✗ 错误: eval-rocksdb 缺少 rocksdb_bench.cpp 或 compile.sh"
    exit 1
fi

export ROCKSDB_DIR
echo "  开始编译..."
bash compile.sh

if [ ! -f "rocksdb_bench" ]; then
    echo "✗ rocksdb_bench 编译失败"
    exit 1
fi

BENCH_SIZE=$(du -h rocksdb_bench | cut -f1)
echo "  ✓ rocksdb_bench 编译成功 ($BENCH_SIZE)"

echo ""
echo "5. 最终验证..."
ls -lh "$ROCKSDB_DIR"/librocksdb.a "$ROCKSDB_DIR"/build/librocksdb.a 2>/dev/null || true
ls -lh "$EVAL_ROCKSDB_DIR/rocksdb_bench"

echo ""
echo "6. 测试运行（--help 前几行）..."
"$EVAL_ROCKSDB_DIR/rocksdb_bench" --help 2>&1 | head -10 || echo "  ⚠ 无法运行（检查运行时库）"

echo ""
echo "================================================================"
echo "编译完成"
echo "================================================================"
echo ""
echo "运行两阶段实验示例:"
echo "  export ROCKSDB_BIN=$EVAL_ROCKSDB_DIR/rocksdb_bench"
echo "  cd $SCRIPT_ROOT && bash test_two_phase_write_small.sh ..."
