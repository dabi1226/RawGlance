#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/.build/native"
mkdir -p "$BUILD_DIR"
NATIVE_TARGET="$(uname -m)-apple-macosx27.0"
xcrun swiftc -swift-version 5 -O -target "$NATIVE_TARGET" \
  -emit-library -static -emit-module -module-name PhotoBrowserCore \
  -emit-module-path "$BUILD_DIR/PhotoBrowserCore.swiftmodule" \
  "$PROJECT_DIR"/Sources/PhotoBrowserCore/*.swift \
  -o "$BUILD_DIR/libPhotoBrowserCore.a"
