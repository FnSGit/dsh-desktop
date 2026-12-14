#!/usr/bin/env bash
# DSH Desktop 一键更新：git pull → submodule → install → build → 打包安装 → 启动验证
# 用法: update.sh [--check] [--no-start] [--channel stable|beta|next]
#   --check     只探测上游有没有更新，不做任何改动
#   --no-start  装完不自动启动
#   --channel   打包哪个通道的包（默认 stable）：
#                 stable → dsh-plugin-desktop（DSH Desktop）
#                 next   → dsh-desktop-next（DSH NEXT）
#                 beta   → dsh-plugin-desktop-beta（DSH Desktop Beta）
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CHECK=false; START=true; CHANNEL=stable; PKG_ARGS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=true ;;
    --no-start) START=false ;;
    --channel) shift; CHANNEL="${1:-}"; [ -n "$CHANNEL" ] || { echo "--channel 需要一个值"; exit 2; } ;;
    --channel=*) CHANNEL="${1#--channel=}" ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

case "$CHANNEL" in
  stable)
    PKG_SCRIPT="$REPO/.agents/skills/dsh-desktop-mac-package/scripts/package-mac-local.sh"
    APP="/Applications/DSH Desktop.app"
    LOG="$HOME/Library/Application Support/DSH Desktop/logs/dsh-$(date +%Y-%m-%d).error.log"
    PORT=43120 ;;
  next)
    PKG_SCRIPT="$REPO/.agents/skills/dsh-desktop-mac-package/scripts/package-variant-local.sh"
    PKG_ARGS="--workspace dsh-desktop-next"
    APP="/Applications/DSH NEXT.app"
    LOG="$HOME/.dsh/logs/desktop-next.log"
    # Next 不固定端口：Host 由官方 0.3.x 运行时分配随机回环端口，没有可轮询的常量。
    PORT="" ;;
  beta)
    PKG_SCRIPT="$REPO/.agents/skills/dsh-desktop-mac-package/scripts/package-variant-local.sh"
    PKG_ARGS="--workspace dsh-plugin-desktop-beta"
    APP="/Applications/DSH Desktop Beta.app"
    LOG="$HOME/Library/Application Support/DSH Desktop Beta/logs/dsh-$(date +%Y-%m-%d).error.log"
    PORT=43121 ;;
  *)
    echo "❌ 未知通道: $CHANNEL（可选 stable / beta / next）"; exit 2 ;;
esac
[ -f "$PKG_SCRIPT" ] || { echo "❌ 找不到打包脚本: $PKG_SCRIPT（通道 $CHANNEL）"; exit 1; }

cd "$REPO"
BRANCH=$(git rev-parse --abbrev-ref HEAD)
LOCAL=$(git rev-parse --short HEAD)
echo "▶ 通道 $CHANNEL，获取远端 ${BRANCH} @ ${LOCAL} ..."
git fetch origin --prune

BEHIND=$(git rev-list --count "HEAD..origin/$BRANCH" 2>/dev/null || echo 0)
AHEAD=$(git rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)

if [ "$CHECK" = true ]; then
  if [ "$BEHIND" -eq 0 ]; then
    echo "✅ 已是最新（本地领先 $AHEAD 个未推送提交）"
  else
    echo "⬇️  可更新，落后 $BEHIND 个提交："
    git log --oneline "HEAD..origin/$BRANCH" | head -10
  fi
  exit 0
fi

# ── 预检 ────────────────────────────────────────────────────────────────
for name in "DSH Desktop.app" "DSH NEXT.app"; do
  if pgrep -f "$name/Contents/MacOS" > /dev/null; then
    echo "▶ 退出运行中的 $name（GUI 占用 node_modules 会导致 install/打包损坏）..."
    pkill -f "$name" || true; sleep 2
  fi
done
if [ -n "$(git status --porcelain)" ]; then
  echo "❌ 工作树有未提交改动，先 commit 或清理（防改动丢失）:"
  git status --short | head -10
  exit 1
fi

# ── 拉取上游 ────────────────────────────────────────────────────────────
if [ "$BEHIND" -gt 0 ]; then
  echo "▶ git pull --rebase（落后 $BEHIND 个提交）..."
  if ! git pull --rebase origin "$BRANCH"; then
    echo "❌ rebase 冲突。放弃重试: git rebase --abort；或手动解决后 git rebase --continue"
    exit 1
  fi
  echo "  已更新到 $(git rev-parse --short HEAD)"
else
  echo "▶ 远端无新提交（本地领先 $AHEAD 个未推送提交），跳过 pull"
fi

echo "▶ 同步 submodule..."
git submodule update --init --recursive

echo "▶ 安装依赖..."
corepack yarn install --immutable

# 依赖残骸防护：ENOTSUP 失败残留的空目录会被 yarn 静默跳过
for probe in dsh-plugin-desktop/node_modules/vite/package.json dsh-plugin-desktop/node_modules/dshmarket/package.json; do
  [ -f "$REPO/$probe" ] || {
    echo "❌ 依赖不完整（$probe 缺失）。修复: rm -rf 根+4个workspace的 node_modules 后 corepack yarn install --immutable"
    echo "   详见 .agents/skills/dsh-desktop-mac-package/SKILL.md 环境红线"
    exit 1
  }
done

echo "▶ 构建..."
corepack yarn build

echo "▶ 打包并安装到 /Applications（通道 $CHANNEL）..."
# shellcheck disable=SC2086 # PKG_ARGS 是要拆分的参数串
bash "$PKG_SCRIPT" $PKG_ARGS --install

# ── 启动验证 ────────────────────────────────────────────────────────────
if [ "$START" = true ]; then
  if [ -n "$PORT" ]; then
    echo "▶ 启动并验证（等待 Web Host 监听 ${PORT}，最长 60s）..."
  else
    echo "▶ 启动并验证（Next 用随机端口，只检查进程存活与启动日志）..."
  fi
  open "$APP"
  OK=false
  for _ in $(seq 1 20); do
    sleep 3
    if [ -n "$PORT" ]; then
      if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | grep -q LISTEN; then OK=true; break; fi
    else
      if pgrep -f "$(basename "$APP")/Contents/MacOS" > /dev/null \
        && grep -q '\[electron\] run.start' "$LOG" 2>/dev/null; then OK=true; break; fi
    fi
  done
  if [ "$OK" = true ]; then
    echo "✅ 更新完成（$CHANNEL）"
  else
    echo "⚠️  启动验证未通过（若在 app 设置里改过端口属误报）。首启排障见 .agents/skills/dsh-desktop-mac-package/SKILL.md"
    tail -5 "$LOG" 2>/dev/null | grep -v frame-ancestors || true
    exit 1
  fi
fi
