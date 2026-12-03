#!/bin/bash
# 发布 GitHub Release：./scripts/release.sh [说明文件]
#   版本号取 Resources/Info.plist 的 CFBundleShortVersionString（发版前先改它并提交推送）。
#   上传到 Release v<版本>：
#     MarkPeak-<版本>.zip  应用内「检查更新…」下载安装用
#     MarkPeak.dmg         手动下载安装用；文件名固定，最新版链接始终为
#                          https://github.com/<仓库>/releases/latest/download/MarkPeak.dmg
#   ./scripts/release.sh --dmg-only  只为已发布的当前版本补传 MarkPeak.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
REPO=$(/usr/libexec/PlistBuddy -c "Print :MarkPeakUpdateRepository" Resources/Info.plist)
TAG="v$VERSION"
DMG_ONLY=false
NOTES=""
for arg in "$@"; do
    case "$arg" in
        --dmg-only) DMG_ONLY=true ;;
        *) NOTES="$arg" ;;
    esac
done

if [ -n "$(git status --porcelain)" ]; then echo "工作区有未提交改动，请先提交。" >&2; exit 1; fi
git fetch -q origin
if [ "$(git rev-parse HEAD)" != "$(git rev-parse '@{u}' 2>/dev/null)" ]; then echo "当前提交尚未推送到远端。" >&2; exit 1; fi
if $DMG_ONLY; then
    gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 || { echo "${TAG} 尚未发布。" >&2; exit 1; }
elif gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    echo "${TAG} 已发布，请先修改 Info.plist 的版本号。" >&2; exit 1
fi

./scripts/build.sh
APP="$ROOT/.build/app.noindex/MarkPeak.app"
OUT="$ROOT/.build/release.noindex"
ZIP="$OUT/MarkPeak-$VERSION.zip"
rm -rf "$OUT" && mkdir -p "$OUT"
DMG="$OUT/MarkPeak.dmg"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
/usr/bin/ditto "$APP" "$STAGE/MarkPeak.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "MarkPeak $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
/usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"
rm -rf "$APP"

if $DMG_ONLY; then
    gh release upload "$TAG" "$DMG" --repo "$REPO" --clobber
    rm -rf "$OUT"
    echo "已为 ${TAG} 上传 MarkPeak.dmg"
    exit 0
fi

if [ -n "$NOTES" ]; then
    gh release create "$TAG" "$ZIP" "$DMG" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "MarkPeak $VERSION" --notes-file "$NOTES"
else
    gh release create "$TAG" "$ZIP" "$DMG" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "MarkPeak $VERSION" --generate-notes
fi
rm -rf "$OUT"
echo "已发布 $TAG"
