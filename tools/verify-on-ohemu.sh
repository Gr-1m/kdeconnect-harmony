#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# verify-on-ohemu.sh —— 在 ohemu（OpenHarmony 模拟器）上构建、安装并取证 UI 的**可重复**流程
#
# 背景：本分支（dev/arkts-standard-ui）已全面切换至标准 ArkUI（Navigation / Tabs / SideBarContainer），
# 不再导入 `@kit.UIDesignKit`，因此无需在构建期对 Index.ets 施加 HDS 降级补丁，直接构建即可。
#
# 用法：
#   tools/verify-on-ohemu.sh            # 构建/签名/安装/启动 → 截图 + 关键日志
#   tools/verify-on-ohemu.sh --revert   # 兼容旧调用（无降级补丁，空操作）
#
# 前置：ohemu 已在跑且 `hdc list targets` 可见（见仓库根 AGENTS.md「模拟器调试」）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SHIM="$HOME/.local/share/ohos_libshim"

if [ "${1:-}" = "--revert" ]; then
  echo "[verify-on-ohemu] 标准 ArkUI 分支无 HDS 降级补丁，无需还原"
  exit 0
fi

echo "[verify-on-ohemu] 构建 + 签名 + 安装（标准 ArkUI，无 HDS 降级）"
LD_LIBRARY_PATH="$SHIM" hvigorw --no-daemon assembleHap >/dev/null
bash tools/sign-debug.sh 2>&1 | grep -E "install bundle successfully|ERROR" | tail -2

echo "[verify-on-ohemu] 启动 app"
bash tools/launch-app.sh restart 2>&1 | tail -2
sleep 10

echo "[verify-on-ohemu] 截图 + 日志取证"
hdc shell "snapshot_display -f /data/local/tmp/verify_shot.jpeg" >/dev/null 2>&1 || true
hdc file recv /data/local/tmp/verify_shot.jpeg /tmp/verify_shot.jpeg >/dev/null 2>&1 || true
echo "  截图: /tmp/verify_shot.jpeg"
echo "  --- 关键日志（应见原生栈启动，无 UIDesignKit SyntaxError）---"
hdc shell "hilog -x | grep -E 'SyntaxError|KDEConnect|KDC' | tail -8" 2>&1 | tail -8 | sed 's/^/  /'
