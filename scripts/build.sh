#!/bin/bash
# 构建 MarkPeak.app：./scripts/build.sh [--install]
#   产物在 .build/app.noindex/MarkPeak.app（.noindex 目录不进 Spotlight）；
#   --install 复制到 /Applications 并向系统注册，同时移除旧的 ~/Applications 副本，本机只保留一份。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/app.noindex/MarkPeak.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
INSTALL=false
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=true ;;
        -h|--help) echo "用法：./scripts/build.sh [--install]"; exit 0 ;;
        *) echo "未知参数：$arg" >&2; exit 2 ;;
    esac
done

if $INSTALL && pgrep -xq MarkPeak; then
    echo "MarkPeak 正在运行，请先退出后再安装。" >&2
    exit 1
fi

cd "$ROOT"
[ -f Resources/AppIcon.icns ] || swift scripts/make-icon.swift Resources
swift build -c release --product MarkPeak
swift build -c release --product MarkPeakQuickLook
BIN="$(swift build -c release --show-bin-path)/MarkPeak"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MarkPeak"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
# macOS 26 的分层图标。没有 Xcode 26 时跳过，系统改用 AppIcon.icns
if ACT=$(xcrun --find actool 2>/dev/null); then
    ICONS=$(mktemp -d)
    "$ACT" Resources/AppIcon.icon --compile "$ICONS" --platform macosx --minimum-deployment-target "$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)" --app-icon AppIcon \
        --output-partial-info-plist "$ICONS/partial.plist" >/dev/null 2>&1 || true
    if [ -f "$ICONS/Assets.car" ]; then
        cp "$ICONS/Assets.car" "$APP/Contents/Resources/"
        plutil -replace CFBundleIconName -string AppIcon "$APP/Contents/Info.plist"
    fi
    rm -rf "${ICONS:?}"
fi
cp -R Resources/web "$APP/Contents/Resources/web"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# 访达空格预览扩展：版本号跟随主应用，网页模板直接用主应用里的那一份
EXT="$APP/Contents/PlugIns/MarkPeakQuickLook.appex"
mkdir -p "$EXT/Contents/MacOS"
cp "$BIN"QuickLook "$EXT/Contents/MacOS/MarkPeakQuickLook"
cp Resources/QuickLook/Info.plist "$EXT/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
    plutil -replace "$key" -string "$(plutil -extract "$key" raw Resources/Info.plist)" "$EXT/Contents/Info.plist"
done
# SwiftPM 把 SDK 版本记成最低系统版本，macOS 26 会按旧界面显示。改成实际使用的 SDK，最低系统版本不变
SDK=$(xcrun --sdk macosx --show-sdk-version)
MIN=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
for binary in "$APP/Contents/MacOS/MarkPeak" "$EXT/Contents/MacOS/MarkPeakQuickLook"; do
    xcrun vtool -set-build-version macos "$MIN" "$SDK" -replace -output "$binary" "$binary" 2>/dev/null
done
# 去掉 SwiftPM 调试映射中的绝对路径，保留 .build 下的原始二进制。
/usr/bin/strip -S "$APP/Contents/MacOS/MarkPeak" "$EXT/Contents/MacOS/MarkPeakQuickLook"
# 固定品牌证书的公开指纹。缺少对应私钥时停止构建。
source scripts/release.conf
# 扩展必须在沙盒里运行，先签扩展再签应用
codesign --force --sign "$identity" --entitlements Resources/QuickLook/QuickLook.entitlements "$EXT" >/dev/null
codesign --force --sign "$identity" "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
echo "已生成 $APP"

if $INSTALL; then
    DEST="/Applications/MarkPeak.app"
    OLD="$HOME/Applications/MarkPeak.app"
    rm -rf "$DEST"
    cp -R "$APP" "$DEST"
    "$LSREGISTER" -f "$DEST"
    if [ -d "$OLD" ]; then
        "$LSREGISTER" -u "$OLD" >/dev/null 2>&1 || true
        rm -rf "$OLD"
    fi
    "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
    rm -rf "$APP"
    echo "已安装到 $DEST"
fi
