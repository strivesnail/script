#include <gflags/gflags.h>
#include <condition_variable>
#include <cctype>
#include <cstring>
#include <cstdlib>
#include <string>
#include <mutex>
#include <thread>
#include <chrono>
#include <random>
#include <algorithm>  // for std::shuffle
#include <vector>     // for std::vector
#include <unistd.h>  // for sysconf
#include <fstream>    // for file I/O
#include <sstream>    // for stringstream
#include <sys/stat.h> // for mkdir
#include <cmath>      // for std::pow
#include <sys/time.h> // for gettimeofday
#include <cstdio>     // for popen, pclose
#include <cinttypes>  // for PRIu64

#include "rocksdb/convenience.h"
#include "rocksdb/db.h"
#include "rocksdb/env.h"
#include "rocksdb/sst_file_manager.h"
#include "rocksdb/statistics.h"
#include "slice.h"
#include "util.h"
#include "indexkey.h"

using GFLAGS_NAMESPACE::ParseCommandLineFlags;
using namespace util;
using Key = IndexKey;

namespace {
// ROCKSDB_COMPACTION_PRI: roundrobin/bcs/min/olseq/osseq (unset -> kMinOverlappingRatio).
rocksdb::CompactionPri CompactionPriFromEnv() {
  const char* e = std::getenv("ROCKSDB_COMPACTION_PRI");
  if (e == nullptr || e[0] == '\0') {
    return rocksdb::kMinOverlappingRatio;
  }
  std::string v(e);
  for (char& c : v) {
    c = static_cast<char>(
        ::toupper(static_cast<unsigned char>(c)));
  }
  if (v == "KROUNDROBIN" || v == "ROUNDROBIN" || v == "RR" || v == "4") {
    return rocksdb::kRoundRobin;
  }
  if (v == "KBYCOMPENSATEDSIZE" || v == "BYCOMPENSATEDSIZE" || v == "BCS" ||
      v == "0") {
    return rocksdb::kByCompensatedSize;
  }
  if (v == "KMINOVERLAPPINGRATIO" || v == "MINOVERLAPPING" || v == "MIN" ||
      v == "MOR" || v == "3") {
    return rocksdb::kMinOverlappingRatio;
  }
  if (v == "KOLDESTLARGESTSEQFIRST" || v == "OLSEQ" || v == "1") {
    return rocksdb::kOldestLargestSeqFirst;
  }
  if (v == "KOLDESTSMALLESTSEQFIRST" || v == "OSSEQ" || v == "2") {
    return rocksdb::kOldestSmallestSeqFirst;
  }
  std::cerr << "[rocksdb_bench][WARN] Unknown ROCKSDB_COMPACTION_PRI=" << e
            << "; using kMinOverlappingRatio.\n";
  return rocksdb::kMinOverlappingRatio;
}

const char* CompactionPriLabel(rocksdb::CompactionPri cp) {
  switch (cp) {
    case rocksdb::kByCompensatedSize:
      return "kByCompensatedSize";
    case rocksdb::kOldestLargestSeqFirst:
      return "kOldestLargestSeqFirst";
    case rocksdb::kOldestSmallestSeqFirst:
      return "kOldestSmallestSeqFirst";
    case rocksdb::kMinOverlappingRatio:
      return "kMinOverlappingRatio";
    case rocksdb::kRoundRobin:
      return "kRoundRobin";
    default:
      return "Unknown";
  }
}
}  // namespace

DEFINE_uint32 (worker_threads, 1, "number of worker threads");
DEFINE_uint64 (report_interval, 1, "Report interval in seconds");
DEFINE_uint64 (stats_interval, 100000000, "Report interval in ops");
DEFINE_uint64 (value_size, 800, "The value size");
DEFINE_uint64 (num, 15000000, "Key space size (range: [1, num]), also the number of writes");
DEFINE_string (db1_path, "/home/usr/fdp-ssd/db1", "RocksDB 数据目录（宿主路径下的 db 位置）");
DEFINE_uint32 (batch, 10000, "rocksdb batch size");
DEFINE_uint32 (add_delay, 0, "Adds a delay in milliseconds to each batch write");
DEFINE_string (key_order_dir, "/home/usr/kernel-exp/key_orders", "Directory to store/load key order files");
DEFINE_string (key_distribution, "uniform", "Key distribution: 'uniform', 'zipfian', or 'hotspot_zipfian'");
DEFINE_string (key_sort, "random", "Key sort order for uniform distribution: 'random', 'ascending', 'descending', or 'random_seed<N>' (e.g., 'random_seed1', 'random_seed2')");
DEFINE_string (key_file_path, "", "Direct path to key order file (if specified, this file will be used instead of auto-generated path)");

namespace {

static void TransformKey (uint64_t rid, IndexKey& index_key) {
    index_key.setKeyLen (sizeof (rid));
    reinterpret_cast<uint64_t*> (&index_key[0])[0] = __builtin_bswap64 (rid);
}

// 获取当前时间戳（秒.微秒格式）
static std::string GetTimestamp() {
    struct timeval tv;
    gettimeofday(&tv, nullptr);
    char buf[64];
    snprintf(buf, sizeof(buf), "%ld.%06ld", tv.tv_sec, tv.tv_usec);
    return std::string(buf);
}

// 获取磁盘使用信息
static std::string GetDiskUsage() {
    FILE* fp = popen("df -h /dev/nvme0n1 2>/dev/null | grep '/dev/nvme0n1' | awk '{print $3\"/\"$2}'", "r");
    if (fp == nullptr) {
        return "N/A";
    }
    
    char buf[128];
    std::string result = "N/A";
    if (fgets(buf, sizeof(buf), fp) != nullptr) {
        // 移除换行符
        size_t len = strlen(buf);
        if (len > 0 && buf[len-1] == '\n') {
            buf[len-1] = '\0';
        }
        result = std::string(buf);
    }
    pclose(fp);
    return result;
}

class Stats {
public:
    int tid_;
    double start_;
    double finish_;
    double seconds_;
    double next_report_time_;
    uint64_t done_;
    uint64_t next_report_;
    uint64_t total_ops_;
    uint64_t last_rocksdb_stats_time_;
    // 最近 1 万条速率：每跨越 1 万条记录时间，用相邻两次时间差算 ops/s
    uint64_t next_10k_boundary_;
    double prev_10k_time_;  // 上一个 1 万边界时刻 (us)
    double curr_10k_time_;  // 当前 1 万边界时刻 (us)

    explicit Stats (int id) : tid_ (id), total_ops_(0), next_10k_boundary_(10000), prev_10k_time_(0), curr_10k_time_(0) { Start (); }

    void SetTotalOps (uint64_t total) { total_ops_ = total; }

    void Start () {
        start_ = NowMicros ();
        next_report_time_ = start_ + FLAGS_report_interval * 1000000;
        next_report_ = 100;
        last_rocksdb_stats_time_ = start_;
        done_ = 0;
        seconds_ = 0;
        finish_ = start_;
        next_10k_boundary_ = 10000;
        prev_10k_time_ = 0;
        curr_10k_time_ = 0;
    }

    void Merge (const Stats& other) {
        done_ += other.done_;
        seconds_ += other.seconds_;
        if (other.start_ < start_) start_ = other.start_;
        if (other.finish_ > finish_) finish_ = other.finish_;
    }

    void Stop () {
        finish_ = NowMicros ();
        seconds_ = (finish_ - start_) * 1e-6;
    }

    void PrintProgressBar () {
        if (total_ops_ == 0) {
                fprintf (stderr, "Thread %d: %llu ops completed\r", tid_, (unsigned long long)done_);
            return;
        }

        double percentage = (double)done_ / total_ops_ * 100.0;
        if (percentage > 100.0) percentage = 100.0;

        const int bar_width = 50;
        int filled = (int)(percentage / 100.0 * bar_width);
        if (filled > bar_width) filled = bar_width;

        std::string bar;
        bar.reserve (bar_width + 10);
        bar += "[";
        for (int i = 0; i < bar_width; i++) {
            if (i < filled) {
                bar += "=";
            } else if (i == filled) {
                bar += ">";
            } else {
                bar += " ";
            }
        }
        bar += "]";

        uint64_t now = NowMicros ();
        double elapsed = (now - start_) / 1000000.0;
        // 优先使用「最近 1 万条」的速率；不足 2 万条时用累计平均
        double ops_per_sec = 0;
        if (next_10k_boundary_ >= 20000 && prev_10k_time_ > 0 && (curr_10k_time_ - prev_10k_time_) > 0) {
            ops_per_sec = 10000.0 / ((curr_10k_time_ - prev_10k_time_) / 1000000.0);
        } else if (elapsed > 0) {
            ops_per_sec = done_ / elapsed;
        }
        double remaining_ops = (total_ops_ > done_) ? (total_ops_ - done_) : 0;
        double eta_seconds = (ops_per_sec > 0) ? remaining_ops / ops_per_sec : 0;

        int eta_hours = (int)(eta_seconds / 3600);
        int eta_mins = (int)((eta_seconds - eta_hours * 3600) / 60);
        int eta_secs = (int)(eta_seconds - eta_hours * 3600 - eta_mins * 60);

            fprintf (stderr, "Thread %d: %s %.1f%% (%llu/%llu) | %.1f ops/s | ETA: %02d:%02d:%02d\r",
                     tid_, bar.c_str (), percentage, (unsigned long long)done_, (unsigned long long)total_ops_,
                     ops_per_sec, eta_hours, eta_mins, eta_secs);
        fflush (stderr);
    }

    inline bool FinishedBatchOp (size_t batch) {
        done_ += batch;
        // 每跨越 1 万条记录时间，用于计算「最近 1 万条」速率
        while (done_ >= next_10k_boundary_) {
            prev_10k_time_ = curr_10k_time_;
            curr_10k_time_ = static_cast<double>(NowMicros());
            next_10k_boundary_ += 10000;
        }
        if ((done_ >= next_report_)) {
            if (next_report_ < 1000)
                next_report_ += 100;
            else if (next_report_ < 5000)
                next_report_ += 500;
            else if (next_report_ < 10000)
                next_report_ += 1000;
            else if (next_report_ < 50000)
                next_report_ += 5000;
            else if (next_report_ < 100000)
                next_report_ += 10000;
            else if (next_report_ < 500000)
                next_report_ += 50000;
            else
                next_report_ += 100000;
            
            PrintProgressBar ();

            if (FLAGS_report_interval == 0 && (done_ % FLAGS_stats_interval) == 0) {
                return 0;
            }
            fflush (stderr);
            fflush (stdout);
        }

        if (FLAGS_report_interval != 0 && NowMicros () > next_report_time_) {
            next_report_time_ += FLAGS_report_interval * 1000000;
            PrintProgressBar ();
            return 1;
        }
        return 0;
    }

    inline bool ShouldPrintRocksDBStats () {
        const uint64_t stats_interval = 30 * 1000000;
        uint64_t now = NowMicros ();
        if (now - last_rocksdb_stats_time_ >= stats_interval) {
            last_rocksdb_stats_time_ = now;
            return true;
        }
        return false;
    }

    void Report (const util::Slice& name) {
        if (done_ < 1) done_ = 1;
        double elapsed = (finish_ - start_) * 1e-6;
        double throughput = (double)done_ / elapsed;
        fprintf(stdout, "%-12s : %11.3f micros/op %lf Mops/s\n", name.ToString ().c_str (),
              elapsed * 1e6 / done_, throughput / 1024 / 1024);
        fflush (stdout);
        fflush (stderr);
    }
};

struct SharedState {
    std::mutex mu;
    std::condition_variable cv;
    int total;
    int num_initialized;
    int num_done;
    bool start;

    SharedState (int total) : total (total), num_initialized (0), num_done (0), start (false) {}
};

struct ThreadState {
    int tid;
    Stats stats;
    SharedState* shared;
    ThreadState (int index) : tid (index), stats (index) {}
};

class Benchmark {
public:
    uint64_t num_;
    int value_size_;
    rocksdb::DB* db1;
    rocksdb::Options options;
    rocksdb::WriteOptions woptions;
    std::shared_ptr<rocksdb::Statistics> statistics_;
    std::shared_ptr<rocksdb::SstFileManager> file_manager;
    std::vector<std::vector<uint64_t>> shuffled_keys_;  // 每个线程的shuffle后的key数组

    Benchmark ()
        : num_ (FLAGS_num),
          value_size_ (FLAGS_value_size),
          db1(nullptr),
          options() {
        woptions.disableWAL = true;
        woptions.sync = false;

        // 关键发现：max_open_files 只限制读取时的文件数，不限制写入/创建新文件时的文件描述符
        // 写入新文件（flush/compaction）时，RocksDB 需要额外的文件描述符，这些不受 max_open_files 限制
        // 所以必须降低并发数，减少同时写入的文件数
        // 修改为 4，允许更多并行 compaction，提高性能
        options.max_background_compactions = 4;  // 修改为 1，允许更多并行 compaction，提高性能
        options.max_background_jobs = 5;  // 改为 5（4 个 compaction + 1 个 flush）
        options.level_compaction_dynamic_level_bytes = false;
        // 关键：Direct IO 可能需要额外的文件描述符，在多线程 + 大量文件的情况下容易耗尽
        // 已禁用 direct IO 以避免文件描述符耗尽问题
        // 注意：禁用 direct IO 会使用 OS 页缓存，可能影响性能，但可以减少文件描述符使用
        options.use_direct_io_for_flush_and_compaction = false;  // 禁用 direct IO
        options.use_direct_reads = false;  // 禁用 direct IO
        options.create_if_missing = true;
        // 启用 Statistics，用于打印 application 层写放大（FLUSH_WRITE_BYTES + COMPACT_WRITE_BYTES / BYTES_WRITTEN）
        statistics_ = rocksdb::CreateDBStatistics();
        options.statistics = statistics_;
        // 设置日志级别为INFO，确保TwoPhaseWriteManager的日志能够输出
        options.info_log_level = rocksdb::InfoLogLevel::INFO_LEVEL;
        // ========== max_open_files 详细说明 ==========
        // 
        // 【关键理解】文件描述符是进程级别的限制，不是线程级别的！
        // - 所有线程共享同一个进程的文件描述符池
        // - ulimit -n 限制的是整个进程可以打开的文件数
        // - 多线程会加剧问题，因为多个线程可能同时需要打开文件
        // - 但根本限制是进程级别的，不是单个线程的限制
        //
        // 1. 作用机制：
        //    - max_open_files 限制 RocksDB **保持打开**用于读取的 SST 文件数
        //    - RocksDB 使用 LRU（Least Recently Used）缓存策略管理这些文件
        //    - 当需要读取一个文件时：
        //      a) 如果文件已经在缓存中（已打开），直接使用，更新 LRU 位置
        //      b) 如果文件不在缓存中，打开文件，加入缓存
        //      c) 如果缓存已满（达到 max_open_files），关闭最久未使用的文件，然后打开新文件
        //
        // 2. 超过 max_open_files 会发生什么：
        //    - RocksDB 会自动关闭最久未使用的文件（LRU 淘汰）
        //    - 这不是错误，而是正常的缓存管理行为
        //    - 但会导致：
        //      * 频繁的文件打开/关闭操作（性能开销）
        //      * 如果文件数 >> max_open_files，几乎每次读取都需要打开文件
        //
        // 3. 为什么设置过大会有问题：
        //    - 如果 max_open_files = 100000，RocksDB 会尝试保持 100000 个文件打开
        //    - 每个打开的文件占用 1 个文件描述符（进程级别）
        //    - 加上 compaction/flush 等后台任务需要的文件描述符（不受 max_open_files 限制）
        //    - 加上多线程写入时打开的文件描述符
        //    - 总文件描述符数（进程级别）可能超过系统限制（ulimit -n）→ "Too many open files" 错误
        //
        // 4. 为什么设置过小会影响性能（关键理解）：
        //    - 如果 max_open_files = 100，但实际有 1600 个文件
        //    - LRU 缓存只能保持 100 个文件打开
        //    - 当需要读取第 101 个文件时：
        //      a) 缓存已满，需要关闭最久未使用的文件（系统调用：close()）
        //      b) 然后打开新文件（系统调用：open()）
        //      c) 这两个系统调用都有开销（内核态切换、文件系统操作等）
        //    - 如果文件数 >> max_open_files，几乎每次读取都需要打开/关闭文件
        //    - 文件打开/关闭是系统调用，有性能开销：
        //      * 系统调用需要从用户态切换到内核态（开销）
        //      * 文件系统需要查找文件、检查权限等（开销）
        //      * 如果使用 Direct IO，还需要额外的对齐检查等（开销）
        //    - 读取性能会显著下降
        //    - 写入时如果需要读取现有文件（检查 key 是否存在），也会变慢
        //
        // 5. 多线程的影响：
        //    - 8 个 worker 线程共享同一个进程的文件描述符池
        //    - 如果每个线程写入时都需要读取文件，8 个线程可能同时需要打开文件
        //    - 这不会增加每个线程的限制，但会增加进程级别的总使用量
        //    - 例如：8 个线程 × 每个线程打开 2 个文件 = 16 个额外的文件描述符
        //
        // 6. 最佳实践：
        //    - 设置为实际文件数的 50-80%，为后台任务预留空间
        //    - 考虑系统文件描述符限制（ulimit -n，进程级别）
        //    - 考虑多线程并发（所有线程共享进程的文件描述符池）
        //    - 考虑 direct IO 可能需要额外的文件描述符
        //    - 如果问题仍然存在，需要进一步降低，甚至降低到 100-200
        //
        // 当前文件数约 1200+，但有多线程 + compaction，设置为 200 平衡性能和稳定性
        // 200 可以保证一定的读取性能，同时为后台任务预留足够的文件描述符空间
        options.max_open_files = 400;  // 设置为 200，平衡性能和文件描述符使用
        options.compression = rocksdb::kNoCompression;
        
        // 将 L0 文件大小设置为 16MB，与其他 Level 保持一致
        options.write_buffer_size = 16 * 1024 * 1024;  // 16MB
        // 降低 L0 compaction 触发阈值，更早触发 compaction
        options.level0_file_num_compaction_trigger = 4;  // 当 L0 有 4 个文件就触发（默认值）
        // 关键：这些参数控制 L0 文件数量，影响写入新文件时的文件描述符使用
        // 如果 L0 文件太多，compaction 时需要同时打开多个文件进行合并，容易耗尽文件描述符
        // 设置合理的值，让 RocksDB 在文件数过多时自动减慢/停止写入，给 compaction 时间追赶
        options.level0_slowdown_writes_trigger = 20;  // 默认值：L0 有 20 个文件时减慢
        options.level0_stop_writes_trigger = 36;     // 默认值：L0 有 36 个文件时停止写入
        // 将所有Level的文件大小统一设置为 8MB
        options.target_file_size_base = 16 * 1024 * 1024;  // 16MB
        options.target_file_size_multiplier = 1;  // 设置为1，使每层文件大小都是16MB（不翻倍）
        // 将每层大小设置为 200 MB（从 150 MB 稍微加大）
        // 这样可以在减少文件描述符使用和保持合理容量之间取得平衡
        options.max_bytes_for_level_base = (uint64_t)(200 * 1024 * 1024);  // 200 MB
        options.max_bytes_for_level_multiplier = 2;  // 保持每层翻倍
        // 增加 max_compaction_bytes 限制到 1GB，允许更大规模的 compaction
        // 解决 Level 0->1 compaction 因文件过多无法选择的问题
        options.max_compaction_bytes = (uint64_t)(1024 * 1024 * 1024);  // 1GB

        file_manager.reset(rocksdb::NewSstFileManager(options.env));
        options.sst_file_manager = file_manager;
        options.compaction_style = rocksdb::kCompactionStyleLevel;
        options.compaction_pri = CompactionPriFromEnv();

        // 打印诊断信息
        std::cerr << "=== RocksDB Configuration ===" << std::endl;
        std::cerr << "max_open_files: " << options.max_open_files << std::endl;
        std::cerr << "use_direct_reads: " << (options.use_direct_reads ? "true" : "false") << std::endl;
        std::cerr << "use_direct_io_for_flush_and_compaction: " 
                  << (options.use_direct_io_for_flush_and_compaction ? "true" : "false") << std::endl;
        std::cerr << "max_background_compactions: " << options.max_background_compactions << std::endl;
        std::cerr << "compaction_pri: " << CompactionPriLabel(options.compaction_pri)
                  << std::endl;
        std::cerr << "System file descriptor limit: " << sysconf(_SC_OPEN_MAX) << std::endl;
        std::cerr << "=============================" << std::endl;

        // 打印环境变量（用于调试）
        const char* enable_phase2_env = getenv("ROCKSDB_ENABLE_PHASE2");
        const char* model_path_env = getenv("ROCKSDB_ML_MODELS_PATH");
        const char* predicted_compaction_env = getenv("ROCKSDB_ENABLE_PREDICTED_COMPACTION");
        const char* compaction_pri_ratio_env = getenv("ROCKSDB_COMPACTION_PRI_RATIO");
        const char* compaction_pri_env = getenv("ROCKSDB_COMPACTION_PRI");
        std::cerr << "[rocksdb_bench] Environment variables:" << std::endl;
        std::cerr << "  ROCKSDB_ENABLE_PHASE2=" << (enable_phase2_env ? enable_phase2_env : "(null)") << std::endl;
        std::cerr << "  ROCKSDB_COMPACTION_PRI=" << (compaction_pri_env ? compaction_pri_env : "(null)")
                  << std::endl;
        std::cerr << "  ROCKSDB_ML_MODELS_PATH=" << (model_path_env ? model_path_env : "(null)") << std::endl;
        std::cerr << "  ROCKSDB_ENABLE_PREDICTED_COMPACTION=" << (predicted_compaction_env ? predicted_compaction_env : "(null)") << std::endl;
        std::cerr << "  ROCKSDB_COMPACTION_PRI_RATIO=" << (compaction_pri_ratio_env ? compaction_pri_ratio_env : "(null)") << std::endl;
        std::cerr << "[rocksdb_bench] Opening database: " << FLAGS_db1_path << std::endl;
        std::cerr.flush();
        
        rocksdb::Status s = rocksdb::DB::Open (options, FLAGS_db1_path, &db1);
        std::cerr << "[rocksdb_bench] DB::Open result: " << (s.ok() ? "OK" : s.ToString()) << std::endl;
        std::cerr.flush();
        
        if (!s.ok ()) {
            std::cerr << "Cannot open database: " << s.ToString () << std::endl;
            std::cerr << "Note: If you see 'Too many open files', check:" << std::endl;
            std::cerr << "  1. System limit: ulimit -n" << std::endl;
            std::cerr << "  2. RocksDB max_open_files setting" << std::endl;
            std::cerr << "  3. Check if RocksDB is using more FDs than expected during compaction" << std::endl;
            exit (1);
        }
    }

    void Run () {
        if (num_ == 0) {
            std::cerr << "Error: --num must be greater than 0" << std::endl;
            exit (1);
        }

        PrintHeader ();
        PrintKeySpaceInfo ();
        
        // 为每个线程准备shuffle后的key数组
        PrepareShuffledKeys();
        
        // 直接运行随机写入benchmark
        RunBenchmark (FLAGS_worker_threads, "randomwrite", &Benchmark::DoSimpleRandomWrite);
        // 跑完后打印一次 RocksDB 统计与 application 层写放大
        PrintRocksDBStats ();
    }
    
    std::string GetKeyOrderFilePath(int tid) {
        // 如果直接指定了key文件路径，使用它
        if (!FLAGS_key_file_path.empty()) {
            return FLAGS_key_file_path;
        }
        
        // 否则自动生成文件名：keys_num_<num>_threads_<threads>_dist_<dist>_sort_<sort>_tid_<tid>.bin
        std::ostringstream oss;
        oss << FLAGS_key_order_dir << "/keys_num_" << num_ 
            << "_threads_" << FLAGS_worker_threads 
            << "_dist_" << FLAGS_key_distribution;
        // 对于uniform分布，添加sort信息
        if (FLAGS_key_distribution == "uniform") {
            oss << "_sort_" << FLAGS_key_sort;
        }
        oss << "_tid_" << tid << ".bin";
        return oss.str();
    }
    
    bool LoadKeysFromFile(int tid, std::vector<uint64_t>& keys) {
        std::string filepath = GetKeyOrderFilePath(tid);
        std::ifstream file(filepath, std::ios::binary);
        
        if (!file.is_open()) {
            return false;
        }
        
        // 读取文件大小
        file.seekg(0, std::ios::end);
        size_t file_size = file.tellg();
        file.seekg(0, std::ios::beg);
        
        // 检查文件大小是否合理（应该是 uint64_t 的倍数）
        if (file_size % sizeof(uint64_t) != 0) {
            std::cerr << "Warning: Invalid key order file size: " << filepath << std::endl;
            file.close();
            return false;
        }
        
        size_t key_count = file_size / sizeof(uint64_t);
        keys.resize(key_count);
        
        // 读取所有 key
        file.read(reinterpret_cast<char*>(keys.data()), file_size);
        file.close();
        
        if (file.good()) {
            std::cerr << "Thread " << tid << ": Loaded " << key_count 
                      << " keys from " << filepath << std::endl;
            return true;
        } else {
            std::cerr << "Warning: Failed to read key order file: " << filepath << std::endl;
            keys.clear();
            return false;
        }
    }
    
    bool SaveKeysToFile(int tid, const std::vector<uint64_t>& keys) {
        // 确保目录存在
        struct stat info;
        if (stat(FLAGS_key_order_dir.c_str(), &info) != 0) {
            // 目录不存在，创建它
            if (mkdir(FLAGS_key_order_dir.c_str(), 0755) != 0) {
                std::cerr << "Error: Failed to create directory: " << FLAGS_key_order_dir << std::endl;
                return false;
            }
        } else if (!(info.st_mode & S_IFDIR)) {
            std::cerr << "Error: " << FLAGS_key_order_dir << " is not a directory" << std::endl;
            return false;
        }
        
        std::string filepath = GetKeyOrderFilePath(tid);
        std::ofstream file(filepath, std::ios::binary);
        
        if (!file.is_open()) {
            return false;
        }
        
        // 写入所有 key
        file.write(reinterpret_cast<const char*>(keys.data()), 
                   keys.size() * sizeof(uint64_t));
        file.close();
        
        if (file.good()) {
            std::cerr << "Thread " << tid << ": Saved " << keys.size() 
                      << " keys to " << filepath << std::endl;
            return true;
        } else {
            std::cerr << "Error: Failed to write key order file: " << filepath << std::endl;
            return false;
        }
    }
    
    // 生成zipfian分布的key
    void GenerateZipfianKeys(int tid, uint64_t key_count, std::vector<uint64_t>& keys) {
        // key值范围：[0, num/4] (例如 num=240000000 时，key空间为 [0, 60000000])
        uint64_t key_space_size = num_ / 4;
        if (key_space_size == 0) key_space_size = 1;
        // key_space_size 现在是 60000000，所以范围是 [0, 60000000]，共 60000001 个key
        
        // Zipfian参数：s=1（标准zipfian）
        double s = 1.0;
        
        // 计算归一化常数 H(N,s) = sum(1/k^s) for k=1 to N
        // 注意：Zipfian分布从k=1开始，所以我们需要处理key=0的特殊情况
        double harmonic_sum = 0.0;
        for (uint64_t k = 1; k <= key_space_size; ++k) {
            harmonic_sum += 1.0 / std::pow(static_cast<double>(k), s);
        }
        
        // 计算每个key的概率权重（key=0到key=key_space_size）
        // key=0的概率设为与key=1相同（或者设为很小的值，这里设为与key=1相同）
        std::vector<double> weights(key_space_size + 1);  // +1 因为包含key=0
        double weight_1 = 1.0 / (std::pow(1.0, s) * harmonic_sum);
        weights[0] = weight_1;  // key=0的权重与key=1相同
        
        for (uint64_t k = 1; k <= key_space_size; ++k) {
            weights[k] = 1.0 / (std::pow(static_cast<double>(k), s) * harmonic_sum);
        }
        
        // 重新归一化权重（因为增加了key=0）
        double total_weight = 0.0;
        for (uint64_t k = 0; k <= key_space_size; ++k) {
            total_weight += weights[k];
        }
        for (uint64_t k = 0; k <= key_space_size; ++k) {
            weights[k] /= total_weight;
        }
        
        // 使用固定种子确保可重复性
        const uint64_t fixed_seed = 0x1234567890ABCDEFULL;
        std::mt19937 gen(fixed_seed + tid);
        std::discrete_distribution<uint64_t> dist(weights.begin(), weights.end());
        
        // 生成key_count个key
        keys.clear();
        keys.reserve(key_count);
        for (uint64_t i = 0; i < key_count; ++i) {
            uint64_t key = dist(gen);  // dist返回[0, key_space_size]，直接得到[0, key_space_size]
            keys.push_back(key);
        }
        
        // 打乱顺序（如果需要）
        // 注意：zipfian分布本身已经是有偏的，通常不需要打乱
    }
    
    // 生成热点zipfian分布的key（60个热点，每个热点4M个key）
    void GenerateHotspotZipfianKeys(uint32_t tid, uint64_t key_count, std::vector<uint64_t>& keys) {
        // 参数设置
        const uint64_t key_space_size = 60000000;  // 值域：[0, 60000000]
        const uint64_t num_hotspots = 60;           // 60个热点
        const uint64_t hotspot_size = 1000000;      // 每个热点大小：1,000,000
        const uint64_t keys_per_hotspot = 4000000; // 每个热点的key数量：4,000,000
        
        // Zipfian参数：s=1（标准zipfian）
        double s = 1.0;
        
        // 计算热点内的zipfian归一化常数 H(hotspot_size, s)
        double harmonic_sum = 0.0;
        for (uint64_t k = 1; k <= hotspot_size; ++k) {
            harmonic_sum += 1.0 / std::pow(static_cast<double>(k), s);
        }
        
        // 计算热点内每个key的概率权重（key=0到key=hotspot_size-1）
        // 在热点内，key=0对应zipfian的rank=1（最高概率），key=1对应rank=2，以此类推
        std::vector<double> hotspot_weights(hotspot_size);
        for (uint64_t k = 0; k < hotspot_size; ++k) {
            // key=k对应zipfian的rank=k+1
            hotspot_weights[k] = 1.0 / (std::pow(static_cast<double>(k + 1), s) * harmonic_sum);
        }
        
        // 重新归一化权重
        double total_weight = 0.0;
        for (uint64_t k = 0; k < hotspot_size; ++k) {
            total_weight += hotspot_weights[k];
        }
        for (uint64_t k = 0; k < hotspot_size; ++k) {
            hotspot_weights[k] /= total_weight;
        }
        
        // 使用固定种子确保可重复性
        const uint64_t fixed_seed = 0x1234567890ABCDEFULL;
        std::mt19937 gen(fixed_seed + tid);
        std::discrete_distribution<uint64_t> hotspot_dist(hotspot_weights.begin(), hotspot_weights.end());
        
        // 生成key_count个key
        keys.clear();
        keys.reserve(key_count);
        
        // 计算当前线程应该处理哪些热点
        uint64_t total_keys = num_ / FLAGS_worker_threads;
        if (tid == FLAGS_worker_threads - 1) {
            total_keys += num_ % FLAGS_worker_threads;
        }
        
        uint64_t thread_start_key_idx = tid * (num_ / FLAGS_worker_threads);
        uint64_t thread_end_key_idx = thread_start_key_idx + key_count;
        
        // 按 hotspot 分组存储 key
        std::vector<std::vector<uint64_t>> hotspot_keys(num_hotspots + 1);  // +1 用于存储超出范围的key
        
        // 遍历所有key位置，确定每个key属于哪个热点
        for (uint64_t key_idx = thread_start_key_idx; key_idx < thread_end_key_idx; ++key_idx) {
            // 确定这个key属于哪个热点
            uint64_t hotspot_id = key_idx / keys_per_hotspot;
            
            // 确保热点ID在有效范围内
            if (hotspot_id >= num_hotspots) {
                // 如果超出热点范围，使用均匀分布填充剩余key
                std::uniform_int_distribution<uint64_t> uniform_dist(0, key_space_size - 1);
                hotspot_keys[num_hotspots].push_back(uniform_dist(gen));
                continue;
            }
            
            // 计算热点区域的起始key
            uint64_t hotspot_start = hotspot_id * hotspot_size;
            
            // 在热点内生成zipfian分布的key
            uint64_t offset_in_hotspot = hotspot_dist(gen);  // [0, hotspot_size-1]
            uint64_t key = hotspot_start + offset_in_hotspot;
            
            hotspot_keys[hotspot_id].push_back(key);
        }
        
        // 在每个 hotspot 内部 shuffle，然后按 hotspot 顺序合并
        std::mt19937 shuffle_gen(fixed_seed + tid + 0x1000);
        keys.clear();
        keys.reserve(key_count);
        
        // 按 hotspot 顺序处理
        for (uint64_t hotspot_id = 0; hotspot_id <= num_hotspots; ++hotspot_id) {
            if (!hotspot_keys[hotspot_id].empty()) {
                // 在每个 hotspot 内部 shuffle
                std::shuffle(hotspot_keys[hotspot_id].begin(), hotspot_keys[hotspot_id].end(), shuffle_gen);
                // 合并到 keys 数组
                keys.insert(keys.end(), hotspot_keys[hotspot_id].begin(), hotspot_keys[hotspot_id].end());
            }
        }
    }
    
    void PrepareShuffledKeys() {
        // 为每个线程创建独立的shuffle后的key数组
        shuffled_keys_.resize(FLAGS_worker_threads);
        
        // 检查key分布类型
        std::string dist_type = FLAGS_key_distribution;
        if (dist_type != "uniform" && dist_type != "zipfian" && dist_type != "hotspot_zipfian") {
            std::cerr << "Error: Invalid key_distribution: " << dist_type 
                      << ". Must be 'uniform', 'zipfian', or 'hotspot_zipfian'" << std::endl;
            exit(1);
        }
        
        // 计算每个线程处理的key数量
        uint64_t keys_per_thread = num_ / FLAGS_worker_threads;
        uint64_t remainder = num_ % FLAGS_worker_threads;
        
        std::cerr << "Preparing shuffled key arrays for " << FLAGS_worker_threads << " threads..." << std::endl;
        std::cerr << "Key distribution: " << dist_type << std::endl;
        std::cerr << "Key order directory: " << FLAGS_key_order_dir << std::endl;
        
        bool all_loaded = true;
        
        // 先尝试从文件加载
        for (uint32_t tid = 0; tid < FLAGS_worker_threads; ++tid) {
            uint64_t expected_count = keys_per_thread;
            if (tid == FLAGS_worker_threads - 1) {
                expected_count += remainder;
            }
            
            if (LoadKeysFromFile(tid, shuffled_keys_[tid])) {
                // 验证加载的 key 数量是否正确
                if (shuffled_keys_[tid].size() != expected_count) {
                    std::cerr << "Warning: Thread " << tid << " loaded " << shuffled_keys_[tid].size() 
                              << " keys, but expected " << expected_count << ". Regenerating..." << std::endl;
                    shuffled_keys_[tid].clear();
                    all_loaded = false;
                }
            } else {
                all_loaded = false;
            }
        }
        
        // 如果所有线程都成功加载，直接返回
        if (all_loaded) {
            std::cerr << "All key orders loaded from files. Using fixed key order." << std::endl;
            return;
        }
        
        // 否则，生成新的 key 顺序
        std::cerr << "Generating new key orders..." << std::endl;
        
        // 使用固定的随机种子，确保每次生成相同的顺序
        const uint64_t fixed_seed = 0x1234567890ABCDEFULL;
        
        for (uint32_t tid = 0; tid < FLAGS_worker_threads; ++tid) {
            uint64_t thread_key_count = keys_per_thread;
            if (tid == FLAGS_worker_threads - 1) {
                thread_key_count += remainder;
            }
            
            // 如果之前加载失败，需要重新生成
            if (shuffled_keys_[tid].empty()) {
                if (dist_type == "uniform") {
                    // Uniform分布：key范围[1, num]，每个key出现一次
                    shuffled_keys_[tid].reserve(thread_key_count);
                    
                    // 计算当前线程的key范围
                    uint64_t start_key = tid * keys_per_thread + 1;  // key从1开始
                    uint64_t end_key = start_key + thread_key_count - 1;
                    
                    // 填充key数组 [start_key, end_key]
                    for (uint64_t key = start_key; key <= end_key; ++key) {
                        shuffled_keys_[tid].push_back(key);
                    }
                    
                    // 根据key_sort参数决定排序方式
                    std::string sort_type = FLAGS_key_sort;
                    if (sort_type == "ascending") {
                        // 升序排序（已经是升序，不需要操作）
                        std::cerr << "Thread " << tid << ": generated " << thread_key_count 
                                  << " keys (uniform, range [" << start_key << ", " << end_key << "], ascending)" << std::endl;
                    } else if (sort_type == "descending") {
                        // 降序排序
                        std::reverse(shuffled_keys_[tid].begin(), shuffled_keys_[tid].end());
                        std::cerr << "Thread " << tid << ": generated " << thread_key_count 
                                  << " keys (uniform, range [" << start_key << ", " << end_key << "], descending)" << std::endl;
                    } else {
                        // 随机排序（默认或random_seed<N>格式）
                        uint64_t shuffle_seed = fixed_seed + tid;
                        
                        // 如果指定了random_seed<N>格式，解析种子编号
                        if (sort_type.find("random_seed") == 0) {
                            std::string seed_str = sort_type.substr(11); // 跳过"random_seed"
                            if (!seed_str.empty()) {
                                try {
                                    uint64_t seed_offset = std::stoull(seed_str);
                                    shuffle_seed = fixed_seed + tid + (seed_offset * 0x1000000ULL); // 使用较大的偏移量避免冲突
                                } catch (...) {
                                    // 解析失败，使用默认种子
                                }
                            }
                        }
                        
                        // 使用指定种子进行 Shuffle
                        std::mt19937 g(shuffle_seed);
                        std::shuffle(shuffled_keys_[tid].begin(), shuffled_keys_[tid].end(), g);
                        
                        std::cerr << "Thread " << tid << ": generated " << thread_key_count 
                                  << " keys (uniform, range [" << start_key << ", " << end_key << "], sort=" << sort_type << ")" << std::endl;
                    }
                } else if (dist_type == "zipfian") {
                    // Zipfian分布：key范围[0, num/4]，生成thread_key_count个key（可能有重复）
                    GenerateZipfianKeys(tid, thread_key_count, shuffled_keys_[tid]);
                    
                    uint64_t key_space_size = num_ / 4;
                    if (key_space_size == 0) key_space_size = 1;
                    std::cerr << "Thread " << tid << ": generated " << thread_key_count 
                              << " keys (zipfian, key space [0, " << key_space_size << "])" << std::endl;
                } else if (dist_type == "hotspot_zipfian") {
                    // 热点Zipfian分布：60个热点，每个热点4M个key，在热点内zipfian分布
                    GenerateHotspotZipfianKeys(tid, thread_key_count, shuffled_keys_[tid]);
                    
                    std::cerr << "Thread " << tid << ": generated " << thread_key_count 
                              << " keys (hotspot_zipfian, 60 hotspots, key space [0, 60000000])" << std::endl;
                }
                
                // 保存到文件
                if (!SaveKeysToFile(tid, shuffled_keys_[tid])) {
                    std::cerr << "Warning: Failed to save key order for thread " << tid << std::endl;
                }
            }
        }
    }

    void DoSimpleRandomWrite (ThreadState* thread) {
        
        rocksdb::WriteBatch wb;
        rocksdb::WriteOptions writeDisableWAL;
        writeDisableWAL.disableWAL = true;

        // 获取基础 keys 数量（从环境变量读取，用于累计显示）
        uint64_t base_keys = 0;
        const char* base_keys_env = getenv("ROCKSDB_BASE_KEYS");
        if (base_keys_env != nullptr) {
            base_keys = std::strtoull(base_keys_env, nullptr, 10);
        }

        // 获取当前线程的shuffle后的key数组
        const std::vector<uint64_t>& keys = shuffled_keys_[thread->tid];
        size_t writes_per_thread = keys.size();

        std::random_device rd;
        std::mt19937 generator(rd() ^ (std::chrono::system_clock::now().time_since_epoch().count() + thread->tid * 0x9e3779b9));
        std::uniform_int_distribution<uint64_t> value_seed_dist(0, UINT64_MAX);

        thread->stats.Start ();
        thread->stats.SetTotalOps (writes_per_thread);

        size_t ind = 0;
        uint64_t success_count = 0;  // 成功写入计数器
        const uint64_t print_interval = 10000;  // 每1万次打印一次
        uint64_t last_success_count = 0;  // 用于检测计数器是否卡住
        uint64_t last_check_time = NowMicros();  // 上次检查时间

        // 顺序遍历shuffle后的key数组
        while (ind < writes_per_thread) {
            uint64_t j = 0;
            for (; j < FLAGS_batch && ind < writes_per_thread; j++, ind++) {
                // 从shuffle后的数组中顺序读取key
                uint64_t key = keys[ind];
                
                Key k;
                TransformKey (key, k);
                
                uint64_t value_seed = value_seed_dist(generator) ^ 
                                      (std::chrono::system_clock::now().time_since_epoch().count() + ind);
                std::string rValue;
                rValue.resize (value_size_);
                std::memcpy (const_cast<char*>(rValue.data ()), &value_seed, sizeof(value_seed));
                if (static_cast<size_t>(value_size_) > sizeof(value_seed)) {
                    std::memcpy (const_cast<char*>(rValue.data()) + sizeof(value_seed), &key, sizeof(key));
                }

                // 先添加到WriteBatch
                wb.Put(rocksdb::Slice ((char*)k.getData (), k.getKeyLen ()), rValue);

                // 然后检查是否达到批量大小，如果是则写入
                if (wb.Count() == FLAGS_batch) {
                    rocksdb::Status s = db1->Write(writeDisableWAL, &wb);
                    size_t batch_count = wb.Count();
                    
                    if (s.ok()) {
                        success_count += batch_count;
                    } else {
                        // 打印错误信息
                        fprintf (stderr, "Thread %d: Write ERROR at count %llu: %s\n", 
                                thread->tid, (unsigned long long)success_count, s.ToString().c_str());
                        fflush (stderr);
                    }
                    
                    wb.Clear();
                    // 添加延迟：给 compaction 时间追赶，避免文件堆积
                    // 如果设置了 FLAGS_add_delay，使用它；否则使用默认的 1ms 延迟
                    uint32_t delay_ms = (FLAGS_add_delay > 0) ? FLAGS_add_delay : 1;
                    std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
                    
                    // 每1万次成功写入打印一次进度
                    // 注意：只有在成功时才打印，如果写入失败success_count不会增加
                    if (s.ok() && success_count % print_interval == 0 && success_count > 0) {
                        std::string timestamp = GetTimestamp();
                        std::string disk_usage = GetDiskUsage();
                        uint64_t total_keys = base_keys + success_count;  // 累计 keys 数量
                        fprintf (stderr, "Thread %d: %llu writes completed (batch_count=%lu)\n", 
                                thread->tid, (unsigned long long)success_count, batch_count);
                        fprintf (stderr, "[写入进度] [timestamp=%s] | 已写入Key数量: %llu | 磁盘使用: %s\n",
                                timestamp.c_str(), (unsigned long long)total_keys, disk_usage.c_str());
                        fflush (stderr);
                    }
                    
                    // 如果写入失败，立即打印错误信息
                    if (!s.ok()) {
                        fprintf (stderr, "Thread %d: Write FAILED at success_count=%llu: %s (batch_count=%lu)\n", 
                                thread->tid, (unsigned long long)success_count, 
                                s.ToString().c_str(), batch_count);
                        fflush (stderr);
                    }
                    
                    // 调试信息：如果success_count长时间不更新，打印警告
                    uint64_t now = NowMicros();
                    if (now - last_check_time > 5000000) {  // 每5秒检查一次
                        if (success_count == last_success_count && success_count > 0) {
                            fprintf (stderr, "Thread %d: WARNING - success_count stuck at %llu for 5+ seconds! "
                                    "Last Write status=%s, batch_count=%lu, current wb.Count()=%u\n", 
                                    thread->tid, (unsigned long long)success_count, 
                                    s.ok() ? "OK" : s.ToString().c_str(), batch_count, (unsigned int)wb.Count());
                            fflush (stderr);
                        }
                        last_success_count = success_count;
                        last_check_time = now;
                    }
                }
            }
            
            (void)thread->stats.FinishedBatchOp (j);
            if (thread->tid == 0 && thread->stats.ShouldPrintRocksDBStats ()) {
                PrintRocksDBStats ();
            }
        }
        
        // Flush剩余的batch
        if (wb.Count() > 0) {
            rocksdb::Status s = db1->Write(writeDisableWAL, &wb);
            size_t batch_count = wb.Count();
            
            if (s.ok()) {
                success_count += batch_count;
            } else {
                // 打印错误信息
                fprintf (stderr, "Thread %d: Final Write ERROR at count %llu: %s (batch_count=%lu)\n", 
                        thread->tid, (unsigned long long)success_count, 
                        s.ToString().c_str(), batch_count);
                fflush (stderr);
            }
                    wb.Clear();
            
            // 如果剩余写入后达到打印间隔，也打印一次
            if (success_count % print_interval == 0 && success_count > 0) {
                std::string timestamp = GetTimestamp();
                std::string disk_usage = GetDiskUsage();
                uint64_t total_keys = base_keys + success_count;  // 累计 keys 数量
                fprintf (stderr, "Thread %d: %llu writes completed (final flush, batch_count=%lu, status=%s)\n", 
                        thread->tid, (unsigned long long)success_count, 
                        batch_count, s.ok() ? "OK" : "ERROR");
                fprintf (stderr, "[写入进度] [timestamp=%s] | 已写入Key数量: %llu | 磁盘使用: %s\n",
                        timestamp.c_str(), (unsigned long long)total_keys, disk_usage.c_str());
                fflush (stderr);
            }
        }
        
        // 打印最终成功写入数
        fprintf (stderr, "Thread %d: Total %llu writes completed\n", 
                thread->tid, (unsigned long long)success_count);
        
        thread->stats.PrintProgressBar ();
        fprintf (stderr, "\n");
    }

    void PrintKeySpaceInfo () {
        fprintf (stdout, "================================================\n");
        fprintf (stdout, "Key Space Information:\n");
        if (FLAGS_key_distribution == "uniform") {
            fprintf (stdout, "  Key space range:     [1, %lu]\n", (uint64_t)num_);
        } else if (FLAGS_key_distribution == "zipfian") {
            uint64_t key_space_size = num_ / 4;
            fprintf (stdout, "  Key space range:     [0, %lu] (zipfian distribution)\n", (uint64_t)key_space_size);
        } else if (FLAGS_key_distribution == "hotspot_zipfian") {
            fprintf (stdout, "  Key space range:     [0, 60000000] (60 hotspots, zipfian within each hotspot)\n");
        } else {
            fprintf (stdout, "  Key space range:     [1, %lu]\n", (uint64_t)num_);
        }
        fprintf (stdout, "  Total writes:        %lu\n", (uint64_t)num_);
        fprintf (stdout, "  Value size:          %lu bytes\n", (uint64_t)value_size_);
        fprintf (stdout, "================================================\n");
        fflush (stdout);
    }

    void PrintRocksDBStats () {
        if (db1 == nullptr) {
            return;
        }
        std::string stats;
        bool ret = db1->GetProperty ("rocksdb.stats", &stats);
        if (ret) {
            fprintf (stdout, "\n========== RocksDB Statistics ==========\n");
            fprintf (stdout, "%s", stats.c_str ());
            fprintf (stdout, "=========================================\n\n");
            fflush (stdout);
        }
        PrintApplicationWriteAmplification();
    }

    // 使用 RocksDB Statistics 打印 application 层写放大（与 rocksdb.stats 中 DB Stats 的 ingest 及 compaction 写一致）
    void PrintApplicationWriteAmplification () {
        if (statistics_ == nullptr) {
            return;
        }
        uint64_t user_bytes = statistics_->getTickerCount(rocksdb::BYTES_WRITTEN);
        uint64_t flush_bytes = statistics_->getTickerCount(rocksdb::FLUSH_WRITE_BYTES);
        uint64_t compact_bytes = statistics_->getTickerCount(rocksdb::COMPACT_WRITE_BYTES);
        double write_amp = (user_bytes > 0)
            ? static_cast<double>(flush_bytes + compact_bytes) / static_cast<double>(user_bytes)
            : 0.0;
        fprintf (stdout, "========== Application Write Amplification ==========\n");
        fprintf (stdout, "  User bytes written (ingest):  %" PRIu64 " (%.2f MB)\n",
                 user_bytes, user_bytes / (1024.0 * 1024.0));
        fprintf (stdout, "  Flush bytes written:          %" PRIu64 " (%.2f MB)\n",
                 flush_bytes, flush_bytes / (1024.0 * 1024.0));
        fprintf (stdout, "  Compaction bytes written:     %" PRIu64 " (%.2f MB)\n",
                 compact_bytes, compact_bytes / (1024.0 * 1024.0));
        fprintf (stdout, "  Application write amplification: %.2f ( (flush + compact) / user )\n",
                 write_amp);
        fprintf (stdout, "=====================================================\n\n");
        fflush (stdout);
    }

    void PrintHeader () {
        fprintf (stdout, "------------------------------------------------\n");
        fprintf (stdout, "Shuffled Sequential Write Benchmark\n");
        fprintf (stdout, "Key distribution:      %s\n", FLAGS_key_distribution.c_str());
        if (FLAGS_key_distribution == "uniform") {
            fprintf (stdout, "Key space:             [1, %lu]\n", (uint64_t)num_);
        } else if (FLAGS_key_distribution == "zipfian") {
            uint64_t key_space_size = num_ / 4;
            fprintf (stdout, "Key space:             [0, %lu] (zipfian distribution)\n", (uint64_t)key_space_size);
        } else if (FLAGS_key_distribution == "hotspot_zipfian") {
            fprintf (stdout, "Key space:             [0, 60000000] (60 hotspots, zipfian within each hotspot)\n");
        }
        fprintf (stdout, "Total writes:          %lu\n", (uint64_t)num_);
        fprintf (stdout, "Value size:            %lu bytes\n", (uint64_t)value_size_);
        fprintf (stdout, "Threads:               %u\n", FLAGS_worker_threads);
        fprintf (stdout, "RocksDB batch:         %u\n", FLAGS_batch);
        fprintf (stdout, "------------------------------------------------\n");
        fflush (stdout);
    }

private:
    struct ThreadArg {
        Benchmark* bm;
        SharedState* shared;
        ThreadState* thread;
        void (Benchmark::*method) (ThreadState*);
    };

    static void ThreadBody (void* v) {
        ThreadArg* arg = reinterpret_cast<ThreadArg*> (v);
        SharedState* shared = arg->shared;
        ThreadState* thread = arg->thread;
        
        {
            std::unique_lock<std::mutex> lck (shared->mu);
            shared->num_initialized++;
            if (shared->num_initialized >= shared->total) {
                shared->cv.notify_all ();
            }
            while (!shared->start) {
                shared->cv.wait (lck);
            }
        }


        thread->stats.Start ();
        (arg->bm->*(arg->method)) (thread);
        thread->stats.Stop ();

        {
            std::unique_lock<std::mutex> lck (shared->mu);
            shared->num_done++;
            if (shared->num_done >= shared->total) {
                shared->cv.notify_all ();
            }
        }
    }

    void RunBenchmark (int thread_num, const std::string& name,
                       void (Benchmark::*method) (ThreadState*)) {
        
        SharedState shared (thread_num);
        ThreadArg* arg = new ThreadArg[thread_num];
        std::thread server_threads[thread_num];
        
        for (int i = 0; i < thread_num; i++) {
            arg[i].bm = this;
            arg[i].method = method;
            arg[i].shared = &shared;
            arg[i].thread = new ThreadState (i);
            arg[i].thread->shared = &shared;
            server_threads[i] = std::thread (ThreadBody, &arg[i]);
        }

        std::unique_lock<std::mutex> lck (shared.mu);
        while (shared.num_initialized < thread_num) {
            shared.cv.wait (lck);
        }

        shared.start = true;
        shared.cv.notify_all ();
        while (shared.num_done < thread_num) {
            shared.cv.wait (lck);
        }

        for (int i = 1; i < thread_num; i++) {
            arg[0].thread->stats.Merge (arg[i].thread->stats);
        }
        arg[0].thread->stats.Report (name);

        for (auto& th : server_threads) th.join ();

        for (int i = 0; i < thread_num; i++) {
            delete arg[i].thread;
        }
        delete[] arg;
    }
};

}  // namespace

int main (int argc, char* argv[]) {
    ParseCommandLineFlags (&argc, &argv, true);
    Benchmark benchmark;
    benchmark.Run ();
    return 0;
}
