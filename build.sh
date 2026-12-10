#!/bin/bash
# build.sh — 用系统 CLT 的 swiftc 编译 + 手工组装 .app（无 Xcode）
# 固化技术方案 v0.1 §1.2 六步。
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
SDK="$(xcrun --show-sdk-path)"
BUILD_DIR="$PROJ_DIR/build"
APP_BUNDLE="$BUILD_DIR/一见.app"
INSTALL_APP="/Applications/一见.app"
PREVIOUS_APP="$BUILD_DIR/.previous-install"

echo "==> SDK: $SDK"

# 收集所有 Swift 源文件（一次性传给 swiftc，Swift 跨文件引用需同一编译命令）
SOURCES=()
while IFS= read -r -d '' f; do
    SOURCES+=("$f")
done < <(find "$PROJ_DIR/Sources" -name '*.swift' -not -path "$PROJ_DIR/Sources/Experimental/*" -print0)

echo "==> 源文件 (${#SOURCES[@]}):"
for s in "${SOURCES[@]}"; do echo "    $s"; done

echo "==> 编译…"
mkdir -p "$BUILD_DIR"
swiftc \
    -O \
    -parse-as-library \
    -module-cache-path "$BUILD_DIR/ModuleCache" \
    -target arm64-apple-macos13 \
    -sdk "$SDK" \
    -framework SwiftUI -framework AppKit \
    "${SOURCES[@]}" \
    -o "$BUILD_DIR/MacTool"

echo "==> 组装 .app bundle…"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
# 阻止 macOS Spotlight 索引 build/ 里的编译产物，避免聚焦搜索出现两个「一见.app」
touch "$BUILD_DIR/.metadata_never_index"

cp "$BUILD_DIR/MacTool" "$APP_BUNDLE/Contents/MacOS/MacTool"
cp "$PROJ_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$PROJ_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$PROJ_DIR"/Resources/Provider*.png "$APP_BUNDLE/Contents/Resources/"

# PkgInfo: 8 字节 APPL????
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> ad-hoc 签名…"
codesign -s - --force --deep "$APP_BUNDLE" 2>&1 || true

if ps -axo comm= | grep -Fxq "$INSTALL_APP/Contents/MacOS/MacTool"; then
    echo "一见正在运行，请退出后重新运行构建，原安装版未更改。" >&2
    exit 1
fi

echo "==> 安装到应用程序目录…"
if [ -e "$PREVIOUS_APP" ]; then
    echo "发现上次安装备份 $PREVIOUS_APP，请先检查处理。" >&2
    exit 1
fi
if [ -e "$INSTALL_APP" ]; then
    mv "$INSTALL_APP" "$PREVIOUS_APP"
fi
if ! mv "$APP_BUNDLE" "$INSTALL_APP"; then
    if [ -e "$PREVIOUS_APP" ]; then
        mv "$PREVIOUS_APP" "$INSTALL_APP"
    fi
    echo "安装失败。" >&2
    exit 1
fi
rm -rf "$PREVIOUS_APP"

echo "==> 完成: $INSTALL_APP"
echo "    运行: open $INSTALL_APP"
