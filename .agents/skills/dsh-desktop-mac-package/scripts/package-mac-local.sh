#!/usr/bin/env bash
# 本地未签名打包 DSH Desktop mac app（arm64，绕过 Xcode 26 actool 依赖）。
# 用法: package-mac-local.sh [--universal] [--install]
#   --universal  双架构合并（需下载 electron x64 zip，慢）
#   --install    打包验证后安装到 /Applications
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DESKTOP="$REPO/dsh-plugin-desktop"
OUT="$DESKTOP/dist/mac-smoke"
ARCH="arm64"
INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --universal) ARCH="universal" ;;
    --install) INSTALL=true ;;
    *) echo "未知参数: $arg"; exit 2 ;;
  esac
done

# 1. 环境：GUI 运行中禁止打包（Electron 占用 node_modules，link 会 ENOTSUP 并残留空目录）
if pgrep -f "DSH Desktop.app/Contents/MacOS" > /dev/null; then
  echo "❌ DSH Desktop 正在运行，先退出再打包: pkill -f 'DSH Desktop.app'"; exit 1
fi

# 2. 依赖健康：node_modules 有 ENOTSUP 残骸时此处拦截（空目录会被 yarn 静默跳过）
for probe in "$DESKTOP/node_modules/vite/package.json" "$DESKTOP/node_modules/dshmarket/package.json"; do
  if [ ! -f "$probe" ]; then
    echo "❌ 依赖不完整（$probe 缺失）。修复: pkill DSH 后 rm -rf 各 workspace node_modules，再 corepack yarn install --immutable"; exit 1
  fi
done

# 3. 构建产物：desktop-cli 必须在位（未构建先跑 corepack yarn build）
[ -f "$DESKTOP/lib/desktop-cli.js" ] || { echo "❌ 未构建，先执行 corepack yarn build"; exit 1; }

# 3.5 Runtime payload（2026-10-24 起新版打包必需）：electron-builder 的 extraResources
# 会校验 .desktop-build/runtime/<arch>/primary-runtime/runtime.json。本地脚本直接调
# electron-builder CLI 绕过了 package-mac.ts 的 prepareDesktopInterpreters，必须手动补这一步。
# node 内置 fetch(undici) 不读 HTTP_PROXY 环境变量，下载 GitHub release 资产需显式代理预加载。
PROXY_IMPORT="$DESKTOP/.node-fetch-proxy.mjs"
if [ ! -f "$PROXY_IMPORT" ]; then
  cat > "$PROXY_IMPORT" <<'MJS'
import { setGlobalDispatcher, ProxyAgent } from 'undici'
const proxy = process.env.HTTPS_PROXY || process.env.HTTP_PROXY
if (proxy) {
  setGlobalDispatcher(new ProxyAgent(proxy))
  console.log(`[proxy] fetch -> ${proxy}`)
}
MJS
fi
echo "▶ 准备 runtime payload（Python/Node/Office，首次较慢）..."
cd "$DESKTOP"
node --import "$PROXY_IMPORT" scripts/prepare-runtime.ts
if [ "$ARCH" = "universal" ]; then
  EB_ARCH="--universal"
  VERIFY_ARCH="universal"
else
  EB_ARCH="--arm64"
  VERIFY_ARCH="arm64"
fi

# 3.6 fs-ext Electron ABI 绑定（2026-12-13 起新版的 afterPack verifyPackagedRuntime 强制校验
# node_modules/fs-ext/prebuilds/<platform>-<arch>/electron.abi<N>.node；官方 dist:mac-smoke 在
# prepareRuntime 里调 prepareFsExtForElectron 编译，本地脚本绕过 package-mac.ts 同样必须手动补）。
echo "▶ 准备 fs-ext Electron 绑定（node-gyp + Electron headers）..."
for slice in $([ "$ARCH" = "universal" ] && echo "arm64 x64" || echo "$ARCH"); do
  # prepare-fs-ext.ts 的 CLI 入口不接参数（按 process.arch 编译），跨架构 slice 走模块 API。
  if [ "$slice" = "$(node -p process.arch)" ]; then
    node scripts/prepare-fs-ext.ts
  else
    node --input-type=module -e "await import('$DESKTOP/scripts/prepare-fs-ext.ts').then(m => m.prepareFsExtForElectron({ platform: 'darwin', arch: '$slice', log: console.log }))"
  fi
done

# 3.7 native 权限与完整性：yarn 禁用 lifecycle 脚本，uv / spawn-helper 落成 0644，
# 而 afterPack 的 verifyPackagedRuntime 要求 X_OK。官方 package-mac.ts 的 prepareRuntime
# 会调 prepareMacUniversalRuntime 修复；本地脚本绕过它，必须按同样口径（含 fs-ext 过滤）补。
echo "▶ 修复 native 可执行位（uv / spawn-helper）..."
node --input-type=module -e "
const fs = await import('node:fs')
const m = await import('$DESKTOP/scripts/mac-universal.ts')
const slices = m.macSmokeExecutableSlices('$ARCH')
m.prepareMacUniversalRuntime({
  desktopRoot: '$DESKTOP',
  nativeEntries: m.MACOS_UNIVERSAL_NATIVE_ENTRIES.filter(
    entry => slices.includes(entry.arch) || !entry.path.startsWith('node_modules/fs-ext/'),
  ),
  exists: fs.existsSync,
  chmod: fs.chmodSync,
})
"

echo "▶ electron-builder 打包（icon 用 .icns 绕过 actool）..."
# verifier 要求目录内只有一个 DMG，先清掉历史产物（含旧版本 DMG 与 blockmap）
rm -f "$OUT"/*.dmg "$OUT"/*.blockmap "$OUT"/latest-mac.yml
DSH_ELECTRON_BUILDER_TRAVERSAL_ONLY=1 CSC_IDENTITY_AUTO_DISCOVERY=false \
  ELECTRON_MIRROR="${ELECTRON_MIRROR:-https://npmmirror.com/mirrors/electron/}" \
  node node_modules/electron-builder/cli.js --mac dmg $EB_ARCH \
  --publish never \
  --config.mac.notarize=false --config.npmRebuild=false \
  --config.mac.icon=build/app-icon.icns \
  --config.directories.output="$OUT"

echo "▶ smoke 验证..."
DSH_MAC_SMOKE_ARCH="$VERIFY_ARCH" node scripts/verify-mac-smoke.ts "$OUT"

# smoke verifier 启动的 dist 产物 app 不会自行退出；运行中的实例会反复向 LaunchServices
# 重新注册，仅 lsregister -u 对运行中 app 不粘（重启后 Launchpad 图标复现，2026-10-12/15 事故）。
# 根治：杀掉实例并删除解包产物（DMG 产物不受影响）。
pkill -f "DSH Desktop.app/Contents/MacOS/DSH" 2>/dev/null || true
sleep 2
rm -rf "$OUT/mac-arm64"

DMG=$(ls "$OUT"/*.dmg | head -1)
echo "✅ 打包完成: $DMG ($(du -h "$DMG" | cut -f1))"

if [ "$INSTALL" = true ]; then
  echo "▶ 安装到 /Applications..."
  pkill -f "DSH Desktop.app" 2>/dev/null || true; sleep 2
  MNT=$(hdiutil attach "$DMG" -nobrowse | awk -F'\t' '/Apple_HFS/{print $NF}' | tail -1)
  trap 'hdiutil detach "$MNT" -quiet' EXIT
  rm -rf "/Applications/DSH Desktop.app"
  cp -R "$MNT/DSH Desktop.app" /Applications/
  xattr -dr com.apple.quarantine "/Applications/DSH Desktop.app" 2>/dev/null || true
  trap - EXIT
  hdiutil detach "$MNT" -quiet
  echo "✅ 已安装 /Applications/DSH Desktop.app（首启排障见 SKILL.md）"
fi
