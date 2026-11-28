#!/bin/zsh
# 编译 zzz-monitor（需要 Xcode Command Line Tools）
set -e
cd "$(dirname "$0")"
swiftc -O -swift-version 5 -parse-as-library zzz_monitor.swift -o zzz-monitor
echo "编译完成 → $(pwd)/zzz-monitor"
