#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

tag=${1:?请提供已发布的版本标签}
dmg="${MODA_APP_NAME}-${tag#v}-arm64.dmg"
feed=$(plutil -extract SUFeedURL raw "$MODA_INFO_PLIST")
assets=$(gh release view "$tag" --json assets)
unset GH_TOKEN
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

url_host() {
    local url=$1 host
    host="${url#https://}"
    host="${host#http://}"
    host="${host%%/*}"
    host="${host%%\?*}"
    host="${host%%\#*}"
    host="${host%%:*}"
    printf '%s' "$host" | tr '[:upper:]' '[:lower:]'
}

is_allowed_download_host() {
    local host=$1 extra_host=${2:-}
    [[ -n "$host" ]] || return 1
    if [[ "$host" == "$r2_host" || "$host" == "github.com" || "$host" == "modainnovation.com" || "$host" == "www.modainnovation.com" ]]; then
        return 0
    fi
    if [[ -n "$extra_host" && "$host" == "$extra_host" ]]; then
        return 0
    fi
    if [[ "$host" == *.githubusercontent.com ]]; then
        return 0
    fi
    return 1
}

r2_base="${MODA_R2_PUBLIC_BASE_URL:-https://dl.modainnovation.com}"
r2_base="${r2_base%/}"
r2_host=$(url_host "$r2_base")
r2_slug="${MODA_R2_APP_SLUG:-}"
if [[ -z "$r2_slug" ]]; then
    repo_source="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
    if [[ -n "$repo_source" ]]; then
        r2_slug="${repo_source#*/}"
    else
        r2_slug="$MODA_APP_SLUG"
    fi
fi
r2_slug=$(printf '%s' "$r2_slug" | tr '[:upper:]' '[:lower:]')
encoded_dmg=$(jq -rn --arg s "$dmg" '$s | @uri')
feed_host=$(url_host "$feed")

# 按用户实际访问的地址下载，校验最终跳转域名并和发布时已验签的文件逐一核对。
check_download() {
    local url=$1 name=$2 extra_host=${3:-} expected actual final_url final_host attempt
    expected=$(jq -er --arg name "$name" '.assets[] | select(.name == $name) | .digest' <<< "$assets")
    for attempt in {1..9}; do
        if final_url=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 -w '%{url_effective}' "$url" -o "$work/$name"); then
            final_host=$(url_host "$final_url")
            if ! is_allowed_download_host "$final_host" "$extra_host"; then
                echo "下载地址跳转至非预期域名（${final_host}）：$url → $final_url" >&2
                return 1
            fi
            actual="sha256:$(shasum -a 256 "$work/$name" | cut -d' ' -f1)"
            if [[ "$actual" == "$expected" ]]; then
                echo "$url → ${name}（${final_url}），$actual"
                return 0
            fi
        fi
        # 官网缓存最新版本两分钟，发布后短时间内可能仍返回上一版。
        if (( attempt < 9 )); then sleep 20; fi
    done
    echo "未能从 $url 取得 $tag 的 ${name}。" >&2
    return 1
}

check_download "$feed" appcast.xml "$feed_host"
url=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$work/appcast.xml")
expected_gh_url="${feed%/latest/download/appcast.xml}/download/$tag/$dmg"
expected_r2_url="${r2_base}/${r2_slug}/${tag}/${encoded_dmg}"
if [[ "$url" != "$expected_gh_url" && "$url" != "$expected_r2_url" ]]; then
    echo "appcast.xml enclosure URL 不匹配预期（GitHub: ${expected_gh_url} 或 R2: ${expected_r2_url}）：${url}" >&2
    exit 1
fi
check_download "$url" "$dmg"

if [[ -n "${MODA_EXTRA_DOWNLOAD_URLS:-}" ]]; then
    while IFS= read -r line; do
        for extra_url in $line; do
            [[ -n "$extra_url" ]] && check_download "$extra_url" "$dmg"
        done
    done <<< "$MODA_EXTRA_DOWNLOAD_URLS"
fi
