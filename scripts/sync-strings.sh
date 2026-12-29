#!/bin/zsh

# 把源码里的界面文案同步到 Support/Localizable.xcstrings。
#
# 文案的键就是中文原文（源语言 zh-Hans），英文翻译写在目录文件里。
# SwiftUI 的 Text("…")、Button("…") 等字面量和 String(localized: "…")
# 都由编译器的 -emit-localized-strings 提取，不需要手工维护键列表。
#
# 用法：
#   zsh scripts/sync-strings.sh          提取并合并，新文案以未翻译状态加入目录
#   zsh scripts/sync-strings.sh --check  只检查，目录需要更新或有未翻译文案时失败（CI 用）

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
CATALOG="${PROJECT_DIR}/Support/Localizable.xcstrings"
CHECK_ONLY=false
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=true

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/arvello-strings.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT
mkdir -p "${WORK_DIR}/stringsdata"

echo "正在提取界面文案…"
# 独立的构建目录，避免提取参数让日常构建缓存全部失效。
swift build \
    --package-path "${PROJECT_DIR}" \
    --scratch-path "${PROJECT_DIR}/.build/strings" \
    -Xswiftc -emit-localized-strings \
    -Xswiftc -emit-localized-strings-path \
    -Xswiftc "${WORK_DIR}/stringsdata" > "$WORK_DIR/build.log" || {
    cat "$WORK_DIR/build.log" >&2
    exit 1
}

WORKING_CATALOG="${WORK_DIR}/Localizable.xcstrings"
if [[ -f "${CATALOG}" ]]; then
    cp "${CATALOG}" "${WORKING_CATALOG}"
else
    print '{"sourceLanguage":"zh-Hans","strings":{},"version":"1.0"}' > "${WORKING_CATALOG}"
fi

xcrun xcstringstool sync "${WORKING_CATALOG}" --stringsdata "${WORK_DIR}"/stringsdata/*.stringsdata

python3 -I "${SCRIPT_DIR}/strings-report.py" "${WORKING_CATALOG}" "${CATALOG}" "${CHECK_ONLY}"

if [[ "$CHECK_ONLY" == true ]]; then
    python3 -I "$SCRIPT_DIR/apply-translations.py" "$WORKING_CATALOG" --check
else
    cp "${WORKING_CATALOG}" "${CATALOG}"
    echo "已更新 ${CATALOG#${PROJECT_DIR}/}"
fi
