#!/bin/bash
set -euo pipefail
# 本脚本不具备完整前端/动画验收能力；维护要求见 ../AGENTS.md。
# 不要反复跑本脚本替代代码诊断，结束位置正确也不能证明中途没有跳动。
printf '%s\n' '注意：本脚本只运行已编码的自动化检查，不能证明前端动画或真实交互正确。' \
  '比例切换必须全过程无滚动；请结合代码路径和实际运行过程检查，不能只看最终位置。'
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/.build/native"
TARGET="$(uname -m)-apple-macosx27.0"
bash "$PROJECT_DIR/scripts/build-core.sh"

RUN_DIR="$PROJECT_DIR/work/validation-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN_DIR"

# Everything except the app's own entry point: the test programs provide their own `main`.
APP_SOURCES=()
for source in "$PROJECT_DIR"/Sources/PhotoBrowser/*.swift; do
  [[ "$(basename "$source")" == "AppMain.swift" ]] && continue
  APP_SOURCES+=("$source")
done

# The core suite now lives in the Xcode test target: run
#   xcodebuild -project PhotoBrowser.xcodeproj -scheme PhotoBrowser test
# That target also carries the shell, wall and glass acceptance tests.

# UI suite: the real app classes driven through AppKit. `-parse-as-library` is required
# because the suite declares `@main` instead of living in a file called main.swift.
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$TARGET" \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lPhotoBrowserCore \
  "${APP_SOURCES[@]}" \
  "$PROJECT_DIR/Tests/ui.swift" -o "$BUILD_DIR/PhotoBrowserUITests"
printf '\n===== 界面测试 =====\n'
"$BUILD_DIR/PhotoBrowserUITests" "$RUN_DIR/ui"

# Static snapshots cannot validate animation over time. No offscreen snapshot renderer here: a window drawn into a PNG is not what the user sees, and
# layout is judged from their real screenshots instead. The sources under Tests/Snapshot/ are kept
# but are deliberately not part of the default run.
printf '\n验证输出目录：%s\n' "$RUN_DIR"
