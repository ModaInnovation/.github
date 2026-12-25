#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

usage() {
    cat <<'EOF'
用法: publish.sh [选项]

选项:
  --notes-file <path>   可选：从文件读取 Release 说明（默认 $MODA_RELEASE_NOTES_FILE）
  -h, --help            显示帮助
EOF
}

notes_file="${MODA_RELEASE_NOTES_FILE:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes-file) notes_file=${2:?缺少 --notes-file 参数}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 1 ;;
    esac
done

compute_sha256() {
    local path=$1
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$path" | awk '{print tolower($1)}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$path" | awk '{print tolower($1)}'
    else
        echo "缺少 shasum 或 sha256sum 工具。" >&2
        return 1
    fi
}

version=$(moda_plist_get CFBundleShortVersionString "$MODA_INFO_PLIST")
tag="v$version"
[[ "$tag" == "$GITHUB_REF_NAME" ]] || exit 1
notes="${MODA_RELEASE_NOTES:-For Macs with Apple silicon running macOS 15 or later.

适用于 Apple 芯片 Mac，需 macOS 15 或更新版本。}"

if [[ -n "$notes_file" ]]; then
    [[ -f "$notes_file" ]] || { echo "未找到发布说明文件：$notes_file" >&2; exit 1; }
    notes_file="$(cd "$(dirname "$notes_file")" && pwd)/$(basename "$notes_file")"
fi

cd "$MODA_OUTPUT_DIR"
dmg="${MODA_APP_NAME}-${version}-arm64.dmg"

# 重试时只允许补齐草稿，已发布的文件始终保留。
if draft=$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null); then
    [[ "$draft" == true ]] || { echo "该版本已发布。" >&2; exit 1; }
elif [[ -n "$notes_file" ]]; then
    gh release create "$tag" --draft --verify-tag --title "${MODA_APP_NAME} $version" --notes-file "$notes_file"
else
    gh release create "$tag" --draft --verify-tag --title "${MODA_APP_NAME} $version" --notes "$notes"
fi

gh release upload "$tag" "$dmg" appcast.xml --clobber
assets=$(gh release view "$tag" --json assets)
for file in "$dmg" appcast.xml; do
    digest="sha256:$(compute_sha256 "$file")"
    jq -e --arg file "$file" --arg digest "$digest" \
        'any(.assets[]; .name == $file and .state == "uploaded" and .digest == $digest)' <<< "$assets" >/dev/null
done
gh release edit "$tag" --draft=false --latest --verify-tag
