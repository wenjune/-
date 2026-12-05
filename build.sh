#!/bin/bash
# 构建 论文带读助手.app（Apple 芯片）
#   ./build.sh            只构建，产物在 dist/
#   ./build.sh --install  构建后安装到 /Applications 并打开
set -euo pipefail
cd "$(dirname "$0")"

# macOS 27 SDK 里 SwiftUI 的 @State 是宏实现，只装了命令行工具（没有完整 Xcode）时缺少宏插件，编不过。
# 这种情况下改用命令行工具自带的上一版 SDK。
SDK_ARGS=()
if ! xcodebuild -version >/dev/null 2>&1; then
    SDKS=/Library/Developer/CommandLineTools/SDKs
    OLD=$(ls -d "$SDKS"/MacOSX26*.sdk "$SDKS"/MacOSX15*.sdk 2>/dev/null | head -1 || true)
    [ -n "$OLD" ] && SDK_ARGS=(--sdk "$OLD")
fi
if [ "${1:-}" = "--sdk-args" ]; then echo "${SDK_ARGS[@]:-}"; exit 0; fi

echo "==> 编译中（arm64）…"
# 编译失败时必须停下，不能拿上一次的产物继续打包
if ! swift build -c release --arch arm64 ${SDK_ARGS[@]+"${SDK_ARGS[@]}"} > /tmp/paperreader-build.log 2>&1; then
    grep -E "error" /tmp/paperreader-build.log | head -10
    echo "编译失败"; exit 1
fi
BIN="$(swift build -c release --arch arm64 ${SDK_ARGS[@]+"${SDK_ARGS[@]}"} --show-bin-path)/PaperReader"
[ -x "$BIN" ] || { echo "编译失败"; exit 1; }

NAME="论文带读助手"
APP="dist/$NAME.app"
rm -rf "$APP"
[ "$BIN" -nt Package.swift ] || true
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PaperReader"
strip -x "$APP/Contents/MacOS/PaperReader" 2>/dev/null || true
cp Resources/Info.plist "$APP/Contents/Info.plist"
# 版本号来自 VERSION 文件，构建号是提交次数
VERSION=$(tr -d '[:space:]' < VERSION)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
cp -R Resources/prompts "$APP/Contents/Resources/prompts"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [ ! -f Resources/AppIcon/AppIcon.icns ]; then
    echo "==> 生成图标…"
    swift run ${SDK_ARGS[@]+"${SDK_ARGS[@]}"} devtool --icon >/dev/null 2>&1 || true
fi
[ -f Resources/AppIcon/AppIcon.icns ] && cp Resources/AppIcon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 没有 Developer ID 证书时用 ad-hoc 签名：只能在本机用；每次重新构建后，系统会要求重新确认一次钥匙串访问。
# 想避免反复确认，可以在「钥匙串访问」里创建一个自签名的代码签名证书，然后 SIGN_IDENTITY="证书名" ./build.sh
# 本机有"PaperReader Local Signing"证书时默认用它：每次构建的签名身份都一样，系统会一直把更新后的 App 认作同一个 App
if [ -z "${SIGN_IDENTITY:-}" ] && security find-identity -p codesigning 2>/dev/null | grep -q "PaperReader Local Signing"; then
    SIGN_IDENTITY="PaperReader Local Signing"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP" >/dev/null 2>&1 || { echo "  (用 $SIGN_IDENTITY 签名失败，改用 ad-hoc)"; codesign --force --deep --sign - "$APP" >/dev/null 2>&1; }
echo "    签名：$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
codesign --verify "$APP" 2>&1 | head -2

echo "==> 完成: ${APP}  版本 ${VERSION}（${BUILD}）  ($(du -sh "$APP" | cut -f1))"
if [ "${1:-}" = "--install" ]; then
    rm -rf "/Applications/$NAME.app"
    cp -R "$APP" /Applications/
    echo "==> 已安装到 /Applications/$NAME.app"
    open "/Applications/$NAME.app"
else
    echo "    安装并打开: ./build.sh --install"
fi
