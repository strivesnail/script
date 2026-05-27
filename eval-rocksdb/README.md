# eval-rocksdb（迁移用）

与 `test_two_phase_write_small.sh` 配套，用于在另一台机器编译 `rocksdb_bench` 可执行文件。

## 依赖

1. 已编译的 **自定义 RocksDB**（本机路径示例）：
   - 源码：`/home/usr/test_environment/rocksdb`，分支 `model`
   - 需存在 `build/librocksdb.a` 或 `librocksdb.a`

2. 系统库：`gflags`、`tbb`、`liburing`、Python 开发库等（见 `compile.sh`）

## 编译

**推荐（完整重编 librocksdb.a + rocksdb_bench）**：在脚本仓库根目录

```bash
cd /path/to/scripts_for_other_machine
export ROCKSDB_DIR=/path/to/rocksdb   # model 分支源码树
bash compile_rocksdb_complete.sh
```

会 `make clean` + `static_lib`（含 `ROCKSDB_ML_PREDICT_PYTHON=1`），再链上新库编 bench。改 `.cc` 后也应走此脚本，避免库与 bench 不同步。

轻量一键（不 clean、不 ML 标志）：`bash compile_all.sh`

仅编 bench：

```bash
cd eval-rocksdb
export ROCKSDB_DIR=/path/to/rocksdb
bash compile.sh
# 生成 ./rocksdb_bench
```

`test_two_phase_write_small.sh` 默认查找：
`${HOME_ROOT}/kernel-exp/eval-rocksdb/rocksdb_bench`  
可把本目录拷到目标机的 `kernel-exp/eval-rocksdb/`，或设置 `ROCKSDB_BIN` 指向生成的二进制。

## 文件说明

| 文件 | 作用 |
|------|------|
| `rocksdb_bench.cpp` | 两阶段写入 benchmark 主程序 |
| `util.h` / `slice.h` / `indexkey.h` | 本地头文件 |
| `compile.sh` | 链接自定义 librocksdb 编译 |
| `compile_with_custom_rocksdb.sh` | 同上（薄封装） |
