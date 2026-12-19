#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

tag=${1:?请提供发布标签}
previous=${2:?请提供上次发布的 appcast.xml 或 --first}
version=${tag#v}
pattern='^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})$'
if [[ "$tag" != v* || ! "$version" =~ $pattern ]]; then
    echo "发布标签应为 v主版本.次版本.修订号。" >&2
    exit 1
fi

plist="$MODA_INFO_PLIST"
configured=$(plutil -extract CFBundleVersion raw "$plist")
[[ "$configured" =~ ^[1-9][0-9]{0,8}$ ]]

if [[ "$previous" == --first ]]; then
    if [[ $(plutil -extract CFBundleShortVersionString raw "$plist") != "$version" ]]; then
        echo "首次发布的标签须与应用版本一致。" >&2
        exit 1
    fi
    echo "首次发布 ${MODA_APP_NAME} ${version}，构建号 ${configured}。"
    exit 0
fi

sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
trap 'rm -rf "$sparkle"' EXIT
"$sparkle/bin/sign_update" --verify -f "$MODA_SIGNING_DIR/sparkle.ed25519" "$previous"

identifier=$(xmllint --nonet --xpath 'string(/rss/channel/*[local-name()="bundleIdentifier"])' "$previous")
[[ "$identifier" == "$MODA_BUNDLE_ID" ]]

last=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/*[local-name()="shortVersionString"])' "$previous")
build=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/*[local-name()="version"])' "$previous")
if [[ ! "$last" =~ $pattern || ! "$build" =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo "上次发布的版本信息无效。" >&2
    exit 1
fi
if [[ "$last" == "$version" || $(printf '%s\n' "$last" "$version" | sort -V | tail -1) != "$version" ]]; then
    echo "发布版本 $version 必须高于 ${last}。" >&2
    exit 1
fi

# 跳过中间版本发布时，确保 Sparkle 构建号至少与本次本机安装包一致，防止构建号倒退。
next=$((build + 1))
if (( configured > next )); then
    next=$configured
fi
[[ "$next" =~ ^[1-9][0-9]{0,8}$ ]]
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$next" "$plist"
echo "${MODA_APP_NAME} ${version}，构建号 ${next}。"
