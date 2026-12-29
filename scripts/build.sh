#!/bin/zsh

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
APP_DIR="${PROJECT_DIR}/dist/Arvello.app"
CONTENTS_DIR="${APP_DIR}/Contents"
ICON_SOURCE_PATH="${PROJECT_DIR}/Support/ArvelloIcon.png"
ICONSET_DIR="${PROJECT_DIR}/.build/Arvello.iconset"
ASSET_CATALOG_DIR="${PROJECT_DIR}/.build/ArvelloAssets.xcassets"
ASSET_ICONSET_DIR="${ASSET_CATALOG_DIR}/AppIcon.appiconset"
ASSET_OUTPUT_DIR="${PROJECT_DIR}/.build/ArvelloAssetOutput"
ASSET_INFO_PATH="${PROJECT_DIR}/.build/ArvelloAssetInfo.plist"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-platform-version)"
BUILD_ARGUMENTS=(
    --package-path "${PROJECT_DIR}"
    -c release
    -Xlinker -platform_version
    -Xlinker macos
    -Xlinker 14.0
    -Xlinker "${SDK_VERSION}"
)

echo "正在构建 Arvello Release 版本…"

# 图标母图是脚本画出来的，不进版本库也能随时重建。
if [[ ! -f "${ICON_SOURCE_PATH}" ]]; then
    swift "${PROJECT_DIR}/scripts/draw-icon.swift" "${ICON_SOURCE_PATH}"
fi

swift "${PROJECT_DIR}/scripts/generate-icon.swift" "${ICON_SOURCE_PATH}" "${ICONSET_DIR}"

rm -rf "${ASSET_CATALOG_DIR}" "${ASSET_OUTPUT_DIR}"
mkdir -p "${ASSET_ICONSET_DIR}" "${ASSET_OUTPUT_DIR}"
ditto "${ICONSET_DIR}" "${ASSET_ICONSET_DIR}"
install -m 644 \
    "${PROJECT_DIR}/Support/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "${ASSET_ICONSET_DIR}/Contents.json"

# 编译成 Assets.car。Dock 和 Finder 认的是这个，
# 光把 PNG 丢进 Resources 只能让「关于」窗口有图标。
xcrun actool "${ASSET_CATALOG_DIR}" \
    --compile "${ASSET_OUTPUT_DIR}" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "${ASSET_INFO_PATH}" \
    --warnings \
    --notices > /dev/null

# SwiftPM 命令行构建会把最低系统版本同时写进 SDK 标记，导致 macOS 26+
# 把系统控件当作旧版兼容应用渲染。明确写入实际 SDK，最低兼容版本仍为 14.0。
swift build "${BUILD_ARGUMENTS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGUMENTS[@]}" --show-bin-path)"

rm -rf "${APP_DIR}"
mkdir -p "${CONTENTS_DIR}/MacOS" "${CONTENTS_DIR}/Resources"
install -m 755 "${BIN_DIR}/Arvello" "${CONTENTS_DIR}/MacOS/Arvello"
install -m 644 "${PROJECT_DIR}/Support/Info.plist" "${CONTENTS_DIR}/Info.plist"
install -m 644 "${ICON_SOURCE_PATH}" "${CONTENTS_DIR}/Resources/ArvelloIcon.png"
ditto "${ASSET_OUTPUT_DIR}/" "${CONTENTS_DIR}/Resources/"
ditto "${BIN_DIR}/Arvello_Arvello.bundle" "${CONTENTS_DIR}/Resources/Arvello_Arvello.bundle"

# 界面文案：源码里写的是中文原文，英文翻译在 String Catalog 里。
# 编译成 <语言>.lproj/Localizable.strings 放进 App 的 Resources，
# SwiftUI 的 Text 和 String(localized:) 默认都从 Bundle.main 查找。
LOCALIZATION_CATALOG="${PROJECT_DIR}/Support/Localizable.xcstrings"
if [[ -f "${LOCALIZATION_CATALOG}" ]]; then
    xcrun xcstringstool compile "${LOCALIZATION_CATALOG}" --output-directory "${CONTENTS_DIR}/Resources"
fi
# 中文是源语言，键本身就是中文，没有翻译条目时直接显示键。
# 仍需要一个 zh-Hans.lproj，系统才会认为 App 支持中文并按用户语言选中它。
mkdir -p "${CONTENTS_DIR}/Resources/zh-Hans.lproj"
[[ -f "${CONTENTS_DIR}/Resources/zh-Hans.lproj/Localizable.strings" ]] \
    || print -n '' > "${CONTENTS_DIR}/Resources/zh-Hans.lproj/Localizable.strings"

# 签名身份的优先级：
# 1. ARVELLO_SIGN_IDENTITY 环境变量（CI 导入 Developer ID 证书后显式传入）；
# 2. 钥匙串里的 Developer ID Application 证书——只有它签的包才能公证；
# 3. Apple Development 证书，本机调试用；
# 4. 临时签名（ad-hoc）。
find_identity() {
    security find-identity -v -p codesigning \
        | sed -n "s/.*\"\($1:[^\"]*\)\".*/\1/p" \
        | head -n 1
}
SIGNING_IDENTITY="${ARVELLO_SIGN_IDENTITY:-}"
if [[ -z "${SIGNING_IDENTITY}" ]]; then
    SIGNING_IDENTITY="$(find_identity 'Developer ID Application')"
fi
if [[ -z "${SIGNING_IDENTITY}" ]]; then
    SIGNING_IDENTITY="$(find_identity 'Apple Development')"
fi

if [[ "${SIGNING_IDENTITY}" == "Developer ID Application:"* ]]; then
    # 公证要求开启 Hardened Runtime 并带安全时间戳。
    # Arvello 只启动 git、ssh 等外部进程，不需要额外的 entitlements。
    codesign --force --deep --options runtime --timestamp --sign "${SIGNING_IDENTITY}" "${APP_DIR}"
    echo "已使用 Developer ID 签名：${SIGNING_IDENTITY}"
elif [[ -n "${SIGNING_IDENTITY}" ]]; then
    codesign --force --deep --options runtime --timestamp=none --sign "${SIGNING_IDENTITY}" "${APP_DIR}"
    echo "已使用开发证书签名：${SIGNING_IDENTITY}"
else
    # 临时签名（ad-hoc）足够本机运行。没有签名的话 Gatekeeper 会直接拒绝启动。
    codesign --force --deep --sign - "${APP_DIR}"
    echo "未找到签名证书，已使用临时签名。"
fi

echo "App 构建完成：${APP_DIR}"
