#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

version=$(plutil -extract CFBundleShortVersionString raw "$MODA_INFO_PLIST")
tag="v$version"
[[ "$tag" == "$GITHUB_REF_NAME" ]] || exit 1
notes="${MODA_RELEASE_NOTES:-For Macs with Apple silicon running macOS 15 or later.

适用于 Apple 芯片 Mac，需 macOS 15 或更新版本。}"

cd "$MODA_OUTPUT_DIR"
dmg="${MODA_APP_NAME}-${version}-arm64.dmg"

# 重试时只允许补齐草稿，已发布的文件始终保留。
if draft=$(gh release view "$tag" --json isDraft --jq .isDraft 2>/dev/null); then
    [[ "$draft" == true ]] || { echo "该版本已发布。" >&2; exit 1; }
else
    gh release create "$tag" --draft --verify-tag --title "${MODA_APP_NAME} $version" --notes "$notes"
fi

gh release upload "$tag" "$dmg" appcast.xml --clobber
assets=$(gh release view "$tag" --json assets)
for file in "$dmg" appcast.xml; do
    digest="sha256:$(shasum -a 256 "$file" | cut -d' ' -f1)"
    jq -e --arg file "$file" --arg digest "$digest" \
        'any(.assets[]; .name == $file and .state == "uploaded" and .digest == $digest)' <<< "$assets" >/dev/null
done
gh release edit "$tag" --draft=false --latest --verify-tag
