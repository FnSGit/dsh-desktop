#!/usr/bin/env bash
# 本地未签名打包 DSH NEXT / DSH Desktop Beta（macOS arm64，绕过 Xcode 26 actool 依赖）。
# 用法: package-variant-local.sh --workspace <dsh-desktop-next|dsh-plugin-desktop-beta> [--install]
#   --install   打包验证后安装到 /Applications
#
# Next 与 Beta 各有完整的官方打包流程（`scripts/package.ts mac-smoke`）：内含 payload 准备、
# beforeBuild/beforePack/afterPack 校验、按 CPU 携带的运行时。不能像 Stable 那样手搓
# electron-builder 参数，只能调官方流程。唯一绕不过去的是 `build.mac.icon` 指向 Icon Composer
# 的 `.icon` 目录，编译它需要 Xcode 26 的 actool（本机只有 Command Line Tools）。故：临时把该
# 字段指向本地生成的 `.icns`，跑完立刻还原并断言还原成功。
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
WORKSPACE=""
INSTALL=false
ARCH="${DSH_MAC_SMOKE_ARCH:-arm64}"
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) shift; WORKSPACE="${1:-}"; [ -n "$WORKSPACE" ] || { echo "--workspace 需要一个值"; exit 2; } ;;
    --workspace=*) WORKSPACE="${1#--workspace=}" ;;
    --install) INSTALL=true ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

case "$WORKSPACE" in
  dsh-desktop-next|dsh-plugin-desktop-beta) ;;
  "") echo "❌ 必须指定 --workspace dsh-desktop-next 或 dsh-plugin-desktop-beta"; exit 2 ;;
  *) echo "❌ 不支持的 workspace: $WORKSPACE（可选 dsh-desktop-next / dsh-plugin-desktop-beta）"; exit 2 ;;
esac
DESKTOP="$REPO/$WORKSPACE"
MANIFEST="$DESKTOP/package.json"
OUT="$DESKTOP/dist/mac-smoke"
[ -f "$MANIFEST" ] || { echo "❌ 找不到 $MANIFEST"; exit 1; }
APP="$(node -p "JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).build.productName")"
[ -n "$APP" ] || { echo "❌ $MANIFEST 没有 build.productName"; exit 1; }
[ -f "$DESKTOP/lib/main.js" ] || [ -f "$DESKTOP/lib/desktop-cli.js" ] || {
  echo "❌ $WORKSPACE 未构建，先 corepack yarn workspace $WORKSPACE build"; exit 1
}

# 1. GUI 运行中禁止打包（Electron 占用 node_modules，link 会 ENOTSUP 并残留空目录）
for name in "DSH NEXT" "DSH Desktop" "DSH Desktop Beta"; do
  if pgrep -f "$name.app/Contents/MacOS" > /dev/null; then
    echo "▶ 退出运行中的 $name ..."
    pkill -f "$name.app" || true; sleep 2
  fi
done

# 2. 依赖健康（空目录会被 yarn 静默跳过）
for probe in "$DESKTOP/node_modules/vite/package.json" "$DESKTOP/node_modules/dshmarket/package.json"; do
  [ -f "$probe" ] || { echo "❌ 依赖不完整（$probe 缺失），先 corepack yarn install --immutable"; exit 1; }
done

# 3. .icns：由 build/app-icon.png 生成（无 Xcode 26 时 .icon 的替代品）
ICNS_DIR="$DESKTOP/.desktop-build/icon"
ICNS="$ICNS_DIR/app-icon.icns"
SRC_PNG="$DESKTOP/build/app-icon.png"
[ -f "$SRC_PNG" ] || { echo "❌ 缺少图标源 $SRC_PNG"; exit 1; }
if [ ! -f "$ICNS" ] || [ "$SRC_PNG" -nt "$ICNS" ]; then
  echo "▶ 生成 .icns（sips + iconutil，替代 actool）..."
  rm -rf "$ICNS_DIR/AppIcon.iconset"; mkdir -p "$ICNS_DIR/AppIcon.iconset"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$SRC_PNG" --out "$ICNS_DIR/AppIcon.iconset/icon_${size}x${size}.png" > /dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$SRC_PNG" --out "$ICNS_DIR/AppIcon.iconset/icon_${size}x${size}@2x.png" > /dev/null
  done
  iconutil -c icns "$ICNS_DIR/AppIcon.iconset" -o "$ICNS"
fi

# 4. 临时改 icon 指向 .icns，跑完（无论成功失败）还原
BACKUP="$(mktemp)"
cp "$MANIFEST" "$BACKUP"
restore() {
  cp "$BACKUP" "$MANIFEST"; rm -f "$BACKUP"
  if grep -q '\.desktop-build/icon/app-icon\.icns' "$MANIFEST"; then
    echo "❌ package.json 的 icon 字段未还原为 build/app-icon.icon，请手动改回"
    return 1
  fi
}
trap restore EXIT

matches=$(grep -c '"icon": "build/app-icon.icon"' "$MANIFEST" || true)
[ "$matches" = "1" ] || { echo "❌ $WORKSPACE/package.json 中 build.mac.icon 匹配数=$matches，预期 1（上游结构变了，脚本需复核）"; exit 1; }
sed -i '' 's|"icon": "build/app-icon.icon"|"icon": ".desktop-build/icon/app-icon.icns"|' "$MANIFEST"
grep -q '"icon": ".desktop-build/icon/app-icon.icns"' "$MANIFEST" || { echo "❌ icon 字段替换失败"; exit 1; }

# node 内置 fetch(undici) 不读 HTTP_PROXY，而运行时准备要下载 GitHub release 资产。
# 生成到 .desktop-build/（已被 .gitignore 覆盖），不污染 skills 目录。
PROXY_IMPORT="$DESKTOP/.desktop-build/node-fetch-proxy.mjs"
if [ ! -f "$PROXY_IMPORT" ]; then
  mkdir -p "$(dirname "$PROXY_IMPORT")"
  cat > "$PROXY_IMPORT" <<'MJS'
import { setGlobalDispatcher, ProxyAgent } from 'undici'
const proxy = process.env.HTTPS_PROXY || process.env.HTTP_PROXY
if (proxy) {
  setGlobalDispatcher(new ProxyAgent(proxy))
  console.log(`[proxy] fetch -> ${proxy}`)
}
MJS
fi

echo "▶ 官方 mac-smoke 打包（$WORKSPACE / $APP / $ARCH，含 payload 准备与 afterPack 校验）..."
cd "$DESKTOP"
DSH_MAC_SMOKE_ARCH="$ARCH" CSC_IDENTITY_AUTO_DISCOVERY=false \
  node --import "$PROXY_IMPORT" scripts/package.ts mac-smoke

restore
trap - EXIT

DMG=$(find "$OUT" -maxdepth 1 -name '*.dmg' | head -1)
[ -n "$DMG" ] || { echo "❌ $OUT 里没有 DMG"; exit 1; }
echo "✅ 打包完成: $DMG ($(du -h "$DMG" | cut -f1))"

if [ "$INSTALL" = true ]; then
  echo "▶ 安装 $APP 到 /Applications ..."
  pkill -f "$APP.app" 2>/dev/null || true; sleep 2
  MNT=$(hdiutil attach "$DMG" -nobrowse | awk -F'\t' '/Apple_HFS/{print $NF}' | tail -1)
  trap 'hdiutil detach "$MNT" -quiet' EXIT
  rm -rf "/Applications/$APP.app"
  cp -R "$MNT/$APP.app" /Applications/
  xattr -dr com.apple.quarantine "/Applications/$APP.app" 2>/dev/null || true
  trap - EXIT
  hdiutil detach "$MNT" -quiet
  echo "✅ 已安装 /Applications/$APP.app"
fi
