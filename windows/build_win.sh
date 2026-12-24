#!/usr/bin/env bash
# 构建 Windows 版单文件 exe（.NET 8 SDK；Windows / macOS / Linux 上均可交叉发布 win-x64）
#
# 用法：
#   ./build_win.sh
#
# 可选环境变量：
#   DOTNET        指定 dotnet 可执行文件（默认 dotnet）
#   DOTNET_ROOT   解压版 / 非 PATH 安装的 .NET SDK 根目录
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
DOTNET_BIN="${DOTNET:-dotnet}"
OUT="$ROOT/dist/win-x64"

if [ -n "${DOTNET_ROOT:-}" ]; then
  export DOTNET_ROOT
  export PATH="$DOTNET_ROOT:$PATH"
fi

if ! command -v "${DOTNET_BIN}" >/dev/null 2>&1; then
  echo "找不到 dotnet（${DOTNET_BIN}）。请安装 .NET 8 SDK，或用 DOTNET=/path/to/dotnet、DOTNET_ROOT=/path/to/dotnet 指定。" >&2
  exit 1
fi

echo "dotnet $("${DOTNET_BIN}" --version) → ${OUT}"
"${DOTNET_BIN}" publish "$ROOT/src/ZZZQueueMonitor/ZZZQueueMonitor.csproj" \
  -c Release -r win-x64 --self-contained true -o "$OUT"

EXE="$OUT/ZZZQueueMonitor.exe"
if [ ! -f "$EXE" ]; then
  echo "构建结束但未找到 ${EXE}" >&2
  exit 1
fi

BYTES="$(wc -c < "$EXE" | tr -d ' ')"
echo "构建完成 → ${EXE}（$((BYTES / 1000000)) MB，${BYTES} 字节）"
