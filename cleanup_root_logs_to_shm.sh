#!/usr/bin/env bash
# 清理根分区上的旧 workplace/log，并把 log 目录指到 /dev/shm（需 sudo 删 root 属主文件）。
set -euo pipefail

OLD_LOG="/home/usr/test_environment/workplace/log"
SHM_LOG="/dev/shm/two_phase_workplace_log"

echo "清理 ${OLD_LOG} 下 root 属主旧实验日志（约 7GB）..."
if [ -d "${OLD_LOG}/experiment_logs" ] || [ -d "${OLD_LOG}/experiment_logs_quick" ]; then
  sudo rm -rf "${OLD_LOG}/experiment_logs" "${OLD_LOG}/experiment_logs_quick" || true
fi

mkdir -p "${SHM_LOG}/experiment_logs"
if [ -L "${OLD_LOG}" ]; then
  :
elif [ -d "${OLD_LOG}" ]; then
  rm -rf "${OLD_LOG}" 2>/dev/null || sudo rm -rf "${OLD_LOG}"
fi
ln -sfn "${SHM_LOG}" "${OLD_LOG}"

echo "完成: workplace/log -> ${SHM_LOG}"
df -h / /dev/shm
ls -la "${OLD_LOG}"
