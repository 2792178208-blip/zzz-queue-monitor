#!/bin/zsh
# 一键运行：自动编译（如需）+ 监控 + 日志落盘 logs/
set -e
set -o pipefail
cd "$(dirname "$0")"
if [ ! -x zzz-monitor ]; then
  echo "首次运行，编译中…"
  swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos${MACOS_MIN:-14.0}" zzz_monitor.swift -o zzz-monitor
fi
mkdir -p logs
./zzz-monitor "$@" 2>&1 | tee "logs/monitor-$(date +%Y%m%d-%H%M%S).log"
