#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
bash "$PROJECT_DIR/scripts/build-core.sh"
BIN_DIR="$PROJECT_DIR/.build/native"
xcrun swiftc -swift-version 5 -O -target "arm64-apple-macosx15.0" \
  -I "$BIN_DIR" -L "$BIN_DIR" -lPhotoBrowserCore \
  "$PROJECT_DIR"/Sources/PhotoBrowser/*.swift -o "$BIN_DIR/PhotoBrowser"
APP_DIR="$PROJECT_DIR/dist/RawGlance.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_DIR/PhotoBrowser" "$APP_DIR/Contents/MacOS/PhotoBrowser"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

cp -R "$PROJECT_DIR"/Sources/PhotoBrowserCore/Resources/*.lproj "$APP_DIR/Contents/Resources/"
# Rebuilding in an existing dist directory must not ship the former dual-mode helper.
rm -f "$APP_DIR/Contents/Resources/SSHPreview.py"
cp "$PROJECT_DIR/Sources/PhotoBrowserCore/Resources/SSHLibraryHelper.py" "$APP_DIR/Contents/Resources/"
cp "$PROJECT_DIR/Sources/PhotoBrowserCore/Resources/SSHOrganizer.py" "$APP_DIR/Contents/Resources/"

# 源码压缩包和浅克隆也保留发布构建号。开发版沿用提交计数递增。
RELEASE_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_DIR/Contents/Info.plist")
if [ -e "$PROJECT_DIR/.git" ] && COUNT=$(git rev-list --count HEAD 2>/dev/null); then
  BUILD_NUMBER=$((COUNT + 1))
  if [ "$BUILD_NUMBER" -gt "$RELEASE_BUILD" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP_DIR/Contents/Info.plist"
  fi
fi

codesign --force --sign - "$APP_DIR"
# 访达显示的是 .app 这个**目录**的时间戳，而上面的 cp 只改目录里的文件，目录自己的时间戳不动，
# 所以一直显示的是第一次创建它的那天。这里补一次，让"修改日期"跟着这次编译走。
touch "$APP_DIR"
# 构建产物与已安装的正式版使用同一标识。只在显式请求时登记此副本。
if [[ "${RAWGLANCE_REGISTER_BUILD:-0}" == 1 ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP_DIR" >/dev/null 2>&1 || true
  mdimport "$APP_DIR" >/dev/null 2>&1 || true
fi
printf '已生成：%s（版本 %s，build %s）\n' "$APP_DIR" \
  "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_DIR/Contents/Info.plist")" \
  "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_DIR/Contents/Info.plist")"
