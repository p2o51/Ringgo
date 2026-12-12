#!/bin/bash
# 构建 Ringgo.app(SPM 可执行 + 手工组装 bundle + 签名:有团队证书时 Developer ID,否则 ad-hoc;SPM 产物名仍为 C2S)
# 用法: Scripts/build-app.sh [debug|release]
#
# release 产出通用二进制(arm64 + x86_64):早期版本只编译宿主架构(本机
# arm64),Intel Mac 用户双击后进程直接不存在(不进活动监视器、无菜单栏图标,
# 且往往连"架构不兼容"提示都被用户划走误认成"没反应")。debug 仍只编译宿主
# 架构,保持日常迭代速度。
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
APP="build/Ringgo.app"
# 2026-12-12 51 同意:本机构建默认改用 Developer ID 签名(团队 M75T74PTC4)。
# ad-hoc 签名下「辅助功能」等 TCC 授权按 cdhash 记,每次重打包都会失效(列表里显示已打开,
# 实际 AXIsProcessTrusted() == false);Developer ID 的 designated requirement 绑定团队,换版不掉授权。
# 没有这张证书的机器(其他贡献者)自动退回 ad-hoc 的 local 模式。
TEAM_ID="M75T74PTC4"
DEFAULT_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n "s/.*\"\(Developer ID Application: .*($TEAM_ID)\)\"/\1/p" | head -n 1)
if [ -n "${C2S_SIGNING_MODE:-}" ]; then
  SIGNING_MODE="$C2S_SIGNING_MODE"
elif [ -n "$DEFAULT_IDENTITY" ]; then
  SIGNING_MODE="developer-id"
else
  SIGNING_MODE="local"
fi
SIGN_IDENTITY="${C2S_SIGN_IDENTITY:-}"
if [ "$SIGNING_MODE" = "developer-id" ] && [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$DEFAULT_IDENTITY"
fi

# 在编译和覆盖现有 build/Ringgo.app 前先锁定签名模式，失败时不留下未签名候选包。
if [ "$SIGNING_MODE" = "local" ]; then
  if [ -n "$SIGN_IDENTITY" ]; then
    echo "❌ 本机构建拒绝使用 C2S_SIGN_IDENTITY；请清除此变量。" >&2
    echo "   要用 Developer ID 就不要设 C2S_SIGNING_MODE=local。" >&2
    exit 2
  fi
elif [ "$SIGNING_MODE" = "developer-id" ]; then
  if [ -z "$SIGN_IDENTITY" ]; then
    echo "❌ Developer ID 模式缺少 C2S_SIGN_IDENTITY。" >&2
    exit 2
  fi
else
  echo "❌ 未知签名模式：$SIGNING_MODE（仅支持 local / developer-id）" >&2
  exit 2
fi

if [ "$SIGNING_MODE" = "local" ] && [ -d "/Applications/Ringgo.app" ]; then
  EXPECTED_ID="dev.ringgo.Ringgo"
  EXPECTED_REQUIREMENT='designated => identifier "dev.ringgo.Ringgo"'
  INSTALLED_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    /Applications/Ringgo.app/Contents/Info.plist 2>/dev/null || true)
  INSTALLED_REQUIREMENT=$(codesign -dr - /Applications/Ringgo.app 2>&1 \
    | sed -n 's/^designated => /designated => /p' || true)
  if [ "$INSTALLED_ID" != "$EXPECTED_ID" ] || [ "$INSTALLED_REQUIREMENT" != "$EXPECTED_REQUIREMENT" ]; then
    echo "❌ 现有 /Applications/Ringgo.app 与稳定本机签名基线不一致，构建已停止。" >&2
    echo "   bundle id：${INSTALLED_ID:-无法读取}" >&2
    echo "   requirement：${INSTALLED_REQUIREMENT:-无法读取}" >&2
    echo "   请先告知用户；签名切换后不能承诺保留屏幕录制授权。" >&2
    exit 3
  fi
fi

# Developer ID 模式:已装的 Ringgo 必须已是同一团队签名,否则说明这是从 ad-hoc 切过来的第一次,
# 需要用户重新授权一次所有权限 —— 必须显式 C2S_ALLOW_IDENTITY_SWITCH=1 才继续。
if [ "$SIGNING_MODE" = "developer-id" ] && [ -d "/Applications/Ringgo.app" ] \
   && [ "${C2S_ALLOW_IDENTITY_SWITCH:-0}" != "1" ]; then
  INSTALLED_REQUIREMENT=$(codesign -dr - /Applications/Ringgo.app 2>&1 \
    | sed -n 's/^designated => /designated => /p' || true)
  case "$INSTALLED_REQUIREMENT" in
    *"subject.OU] = $TEAM_ID"*|*"subject.OU] = \"$TEAM_ID\""*) ;;
    *)
      echo "❌ 现有 /Applications/Ringgo.app 不是团队 $TEAM_ID 的 Developer ID 签名,构建已停止。" >&2
      echo "   requirement：${INSTALLED_REQUIREMENT:-无法读取}" >&2
      echo "   切换签名后用户要重新授权屏幕录制/辅助功能/麦克风;确认过再用 C2S_ALLOW_IDENTITY_SWITCH=1。" >&2
      exit 3
      ;;
  esac
fi

case "$(uname -m)" in
  arm64) HOST_TRIPLE="arm64-apple-macosx" ;;
  x86_64) HOST_TRIPLE="x86_64-apple-macosx" ;;
  *) echo "❌ 未知宿主架构: $(uname -m)" >&2; exit 1 ;;
esac

BUILD_SYSTEM_ARGS=()
if swift build --help 2>&1 | grep -q -- '--build-system'; then
  BUILD_SYSTEM_ARGS=(--build-system native)
fi

if [ "$CONFIG" = "release" ]; then
  swift build "${BUILD_SYSTEM_ARGS[@]}" -c release --triple arm64-apple-macosx
  swift build "${BUILD_SYSTEM_ARGS[@]}" -c release --triple x86_64-apple-macosx
  BUNDLE_DIR=".build/$HOST_TRIPLE/release"
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  lipo -create \
    ".build/arm64-apple-macosx/release/C2S" \
    ".build/x86_64-apple-macosx/release/C2S" \
    -output "$APP/Contents/MacOS/Ringgo"
else
  swift build "${BUILD_SYSTEM_ARGS[@]}" -c "$CONFIG" --triple "$HOST_TRIPLE"
  BUNDLE_DIR=".build/$HOST_TRIPLE/$CONFIG"
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp "$BUNDLE_DIR/C2S" "$APP/Contents/MacOS/Ringgo"
fi

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 本地化资源(zh-Hans/en/ja):.lproj 直接放 .app 的 Contents/Resources,
# 由 Bundle.main(见 Localization.swift 的 L10n)按系统首选语言 / 按 App 语言偏好查表。
# 由 Scripts/l10n/gen-strings.py 从 Scripts/l10n/l10n.json 生成,改文案先重跑它。
for lproj in Resources/*.lproj; do
  [ -d "$lproj" ] && cp -R "$lproj" "$APP/Contents/Resources/" || true
done

# SPM 资源 bundle(纯数据,和架构无关,任一 triple 产物都一样)。放标准位置
# Contents/Resources —— SwiftPM 给可执行 target 生成的 resource_bundle_accessor
# .swift 只认 Bundle.main.bundleURL(.app 包根)拼 bundle 名,压根不知道
# Contents/Resources 这层 macOS 约定,曾经导致 Bundle.module 在任何非开发机上
# 都找不到、直接 fatalError 崩溃(MenuBarIcon.swift 已改用手写查找,不再依赖
# Bundle.module,见该文件注释)。放去 .app 包根会让 codesign 报
# "unsealed contents present in the bundle root" 且验签失败,所以老老实实按
# 标准位置放。
for bundle in "$BUNDLE_DIR"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/" || true
done

# 本地开发固定使用 ad-hoc 签名，但显式写入稳定 designated requirement。
# 否则 codesign 会把每次构建的 cdhash 当作身份，Screen Recording 的 TCC
# 授权会在每次二进制变化后看似“已开启”却实际失效。
#
# 有团队证书时默认走 Developer ID(见文件开头);上面的基线检查保证不会悄悄从 ad-hoc 切过来。
# Hardened Runtime 的资源访问声明(麦克风、「照片」)两条签名线都要带,
# 否则录屏开麦克风 / 实况照片写图库会被系统静默拒绝。
ENTITLEMENTS="Resources/Ringgo.entitlements"
if [ "$SIGNING_MODE" = "local" ]; then
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign - \
    --requirements '=designated => identifier "dev.ringgo.Ringgo"' \
    "$APP"
else
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"
echo "✅ 构建完成: $APP ($(lipo -archs "$APP/Contents/MacOS/Ringgo" 2>/dev/null || echo "$(uname -m)"))"
echo "   运行: open $APP"
