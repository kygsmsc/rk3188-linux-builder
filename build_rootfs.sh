#!/bin/bash
# ============================================================
# build_rootfs.sh —— 纯净根文件系统构建入口
#
# 真正的逻辑都在 rootfs/common.sh 里，这里只负责：
#   1. 定 SCRIPT_DIR（这样从任何目录调用都能找到 rootfs/）
#   2. 决定 MODE
#   3. source common.sh 并调用 main
#
# MODE 决定产物目录名（见 common.sh 第 72 行）：
#   ttl -> pure_rootfs/       老 TTL 刷机包用
#   usb -> usb_pure_rootfs/   GitHub Actions 用这个
#
# ⚠️ 不要把 MODE 写死成 ttl。
#    build.yml 的步骤 5 会 `export MODE=usb`，步骤 7 去 usb_pure_rootfs/
#    打 rootfs.img。写死 ttl 会让产物跑到 pure_rootfs/，步骤 7 找不到。
#    这里用 ${MODE:-ttl}：外部给了就听外部的，没给才退回 ttl。
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MODE="${MODE:-ttl}"

source "$SCRIPT_DIR/rootfs/common.sh"
main
