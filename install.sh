#!/usr/bin/env bash
# 兼容入口：实际执行 download.sh（下载依赖并安装）。
# 两个正式脚本是 download.sh 与 uninstall.sh。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${SCRIPT_DIR}/download.sh" "$@"