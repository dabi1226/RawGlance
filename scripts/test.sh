#!/bin/bash
set -euo pipefail
# 本脚本不具备完整前端/动画验收能力；维护要求见 ../AGENTS.md。
# 不要反复跑本脚本替代代码诊断，结束位置正确也不能证明中途没有跳动。
printf '%s\n' '注意：本脚本只运行已编码的自动化检查，不能证明前端动画或真实交互正确。' \
  '比例切换必须全过程无滚动；请结合代码路径和实际运行过程检查，不能只看最终位置。'
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/.build/native"
TARGET="arm64-apple-macosx15.0"
bash "$PROJECT_DIR/scripts/build-core.sh"

RUN_DIR="$PROJECT_DIR/work/validation-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR"

# 保留 AppMain 中的偏好定义，仅由 Tests/ui.swift 提供入口。
APP_SOURCES=("$PROJECT_DIR"/Sources/PhotoBrowser/*.swift)

# The core suite now lives in the Xcode test target: run
#   xcodebuild -project PhotoBrowser.xcodeproj -scheme PhotoBrowser test
# That target also carries the shell, wall and glass acceptance tests.

# UI suite: the real app classes driven through AppKit. `-parse-as-library` is required
# because the suite declares `@main` instead of living in a file called main.swift.
TEST_CONTENTS="$RUN_DIR/PhotoBrowserUITests.app/Contents"
mkdir -p "$TEST_CONTENTS/MacOS" "$TEST_CONTENTS/Resources"
cp -R "$PROJECT_DIR"/Sources/PhotoBrowserCore/Resources/*.lproj "$TEST_CONTENTS/Resources/"
cp "$PROJECT_DIR/Sources/PhotoBrowserCore/Resources/SSHLibraryHelper.py" "$TEST_CONTENTS/Resources/"
cp "$PROJECT_DIR/Sources/PhotoBrowserCore/Resources/SSHOrganizer.py" "$TEST_CONTENTS/Resources/"
cp "$PROJECT_DIR/Resources/Info.plist" "$TEST_CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier -string io.github.dabi1226.RawGlance.UITests "$TEST_CONTENTS/Info.plist"
plutil -replace CFBundleExecutable -string PhotoBrowserUITests "$TEST_CONTENTS/Info.plist"
xcrun swiftc -swift-version 5 -O -D STANDALONE_UI_TEST -parse-as-library -target "$TARGET" \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lPhotoBrowserCore \
  "${APP_SOURCES[@]}" \
  "$PROJECT_DIR/Tests/ui.swift" -o "$TEST_CONTENTS/MacOS/PhotoBrowserUITests"
printf '\n===== 界面测试 =====\n'
"$TEST_CONTENTS/MacOS/PhotoBrowserUITests" "$RUN_DIR/ui" -AppleLanguages "(zh-Hans)"

# Static snapshots cannot validate animation over time. No offscreen snapshot renderer here: a window drawn into a PNG is not what the user sees, and
# layout is judged from their real screenshots instead. The sources under Tests/Snapshot/ are kept
# but are deliberately not part of the default run.
printf '\n验证输出目录：%s\n' "$RUN_DIR"
