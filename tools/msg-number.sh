#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
# SPDX-License-Identifier: GPL-2.0-or-later
#
# MSG 统一序列取号脚本（堵撞号根因，2026-12-13）
#
# 背景：2026-12-12 起 AgentsConversion 改用**统一编号序列**（登记表文件头规则 2：
# 同一编号不得被两个 agent 使用）。当日连续两次撞号（MSG269 / MSG297）根因都是
# 「只查自己 agent 的序列、没查全局占用」。本脚本在发消息前查**全局**最高编号并
# 报下一个空闲号，杜绝第三连撞。
#
# 用法：
#   tools/msg-number.sh            # 报全局最高 + 下一个空闲号（建议每次发 MSG 前跑）
#   tools/msg-number.sh 300        # 校验指定编号是否空闲（空闲→exit 0；占用→exit 1）
#
# 注意：只查主工作区 AgentsConversion/（各车道经 Syncthing 共享同一目录，
# 文件名 MSG<N>From<Agent>_TO_<target>.md 全局唯一即可）。
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONV="$REPO/AgentsConversion"

if [ ! -d "$CONV" ]; then
  echo "错误：找不到 $CONV" >&2
  exit 2
fi

# 收集全局已用编号（文件名 MSG<N>From* 中的 N，去重升序）
used="$(cd "$CONV" && ls MSG[0-9]*From* 2>/dev/null | grep -oE '^MSG[0-9]+' | grep -oE '[0-9]+' | sort -n | uniq)"

if [ "${1:-}" != "" ]; then
  n="$1"
  if echo "$used" | grep -qx "$n"; then
    echo "MSG$n 已被占用："
    (cd "$CONV" && ls "MSG${n}From"* 2>/dev/null | sed 's|^|  |')
    exit 1
  fi
  echo "MSG$n 空闲，可用。"
  exit 0
fi

max=0
for n in $used; do
  [ "$n" -gt "$max" ] && max="$n"
done

echo "全局最高编号：MSG$max"
next=$((max + 1))
# 跳过连续占用（理论上不会，但防御）
while echo "$used" | grep -qx "$next"; do
  next=$((next + 1))
done
echo "下一个空闲号：MSG$next"
echo ""
echo "占用明细（最高 5 个）："
for n in $(echo "$used" | tail -5); do
  files="$(cd "$CONV" && ls "MSG${n}From"* 2>/dev/null | sed 's|^MSG[0-9]*From||; s|_TO_.*||' | tr '\n' ',' | sed 's/,$//')"
  echo "  MSG$n: $files"
done
echo ""
echo "提醒：发 MSG 前跑本脚本；编号写入文件名与文内标题须一致；撞号须改名并登记 MSG_REGISTRY.md。"
