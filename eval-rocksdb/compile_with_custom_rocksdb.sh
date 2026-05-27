#!/bin/bash
# 使用修改后的RocksDB编译rocksdb_bench

echo "编译 rocksdb_bench (使用修改后的RocksDB)..."

ROCKSDB_DIR="/home/usr/test_environment/rocksdb"
ROCKSDB_INCLUDE="${ROCKSDB_DIR}/include"
ROCKSDB_LIB="${ROCKSDB_DIR}/librocksdb.a"

if [ ! -f "${ROCKSDB_LIB}" ]; then
    echo "错误: RocksDB库不存在: ${ROCKSDB_LIB}"
    echo "请先编译RocksDB: cd ${ROCKSDB_DIR} && make librocksdb.a"
    exit 1
fi

g++ -std=c++20 -ggdb -o rocksdb_bench rocksdb_bench.cpp \
-I"${ROCKSDB_INCLUDE}" \
-Wl,--start-group \
"${ROCKSDB_LIB}" \
-Wl,--end-group \
-Wl,--unresolved-symbols=ignore-all \
-lpthread -lz -luring -lsnappy -llz4 -lzstd -lbz2 -ldl -lstdc++fs -lgflags -ltbb -lpython3.10

if [ $? -eq 0 ]; then
    echo "✓ 编译成功！"
    echo "  使用RocksDB: ${ROCKSDB_LIB}"
else
    echo "✗ 编译失败"
    exit 1
fi
