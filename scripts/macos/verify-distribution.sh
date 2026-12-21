#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

tag=${1:?请提供已发布的版本标签}
version="${tag#v}"
dmg="${MODA_APP_NAME}-${version}-arm64.dmg"
feed=$(plutil -extract SUFeedURL raw "$MODA_INFO_PLIST")
assets=$(gh release view "$tag" --json assets)
unset GH_TOKEN
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

command -v python3 >/dev/null 2>&1 || { echo "缺少 python3。" >&2; exit 1; }

file_size_bytes() {
    local path=$1
    if stat -f %z "$path" >/dev/null 2>&1; then
        stat -f %z "$path"
    else
        stat -c %s "$path"
    fi
}

parse_https_host() {
    local url=$1
    python3 - "$url" <<'PY'
import re
import sys
from urllib.parse import urlsplit

url = sys.argv[1]
if any(ch.isspace() or ord(ch) < 0x20 for ch in url):
    raise SystemExit("URL 含非法空白或控制字符")
parts = urlsplit(url)
if parts.scheme.lower() != "https":
    raise SystemExit(f"仅允许 https:// 协议：{parts.scheme or '<empty>'}")
if parts.username is not None or parts.password is not None or "@" in parts.netloc:
    raise SystemExit("URL 禁止包含 userinfo（@）")
host = (parts.hostname or "").lower().rstrip(".")
if not host or len(host) > 253 or not re.fullmatch(
    r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*",
    host,
):
    raise SystemExit(f"非法主机名：{host or '<empty>'}")
print(host)
PY
}

validate_download_url() {
    local url=$1 extra_host=${2:-} host
    host=$(parse_https_host "$url") || return 1
    case "$host" in
        "$r2_host"|github.com|objects.githubusercontent.com|release-assets.githubusercontent.com|github-releases.githubusercontent.com|modainnovation.com|www.modainnovation.com)
            printf '%s' "$host"
            return 0
            ;;
    esac
    if [[ -n "$extra_host" && "$host" == "$extra_host" ]]; then
        printf '%s' "$host"
        return 0
    fi
    echo "主机名不在白名单内：${host}" >&2
    return 1
}

r2_base="${MODA_R2_PUBLIC_BASE_URL:-https://dl.modainnovation.com}"
r2_base="${r2_base%/}"
r2_host=$(parse_https_host "$r2_base") || { echo "无效的 R2 公网基址：$r2_base" >&2; exit 1; }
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
feed_host=$(parse_https_host "$feed") || { echo "无效的 SUFeedURL：$feed" >&2; exit 1; }

expected_r2_url="${r2_base}/${r2_slug}/${tag}/${encoded_dmg}"
expected_gh_url=""
is_github_feed=false
if [[ "$feed_host" == "github.com" && "$feed" == */latest/download/appcast.xml ]]; then
    is_github_feed=true
    expected_gh_url="${feed%/latest/download/appcast.xml}/download/$tag/$dmg"
fi

# 按用户实际访问的地址下载，严格校验 HTTPS 与最终跳转域名，并核对 SHA-256。
check_download() {
    local url=$1 name=$2 extra_host=${3:-} expected actual final_url attempt
    expected=$(jq -er --arg name "$name" '.assets[] | select(.name == $name) | .digest' <<< "$assets")
    for attempt in {1..9}; do
        if final_url=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 -w '%{url_effective}' "$url" -o "$work/$name"); then
            if ! validate_download_url "$final_url" "$extra_host" >/dev/null; then
                echo "下载地址跳转至非预期 URL：$url → $final_url" >&2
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

# 校验 R2 版（或自定义更新源）appcast.xml：不与 GitHub Release appcast.xml 比对整文件 SHA-256，
# 改为验证 XML 结构、bundleIdentifier、版本、enclosure URL 与签名字段，随后再核对 DMG 实测 SHA-256。
check_r2_feed() {
    local url=$1 final_url attempt enc_url enc_ver enc_sig enc_len enc_bundle
    for attempt in {1..9}; do
        if final_url=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 -w '%{url_effective}' "$url" -o "$work/appcast.xml"); then
            if ! validate_download_url "$final_url" "$feed_host" >/dev/null; then
                echo "更新源跳转至非预期 URL：$url → $final_url" >&2
                return 1
            fi
            if xmllint --nonet --noout "$work/appcast.xml" 2>/dev/null; then
                enc_url=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$work/appcast.xml" 2>/dev/null || true)
                enc_ver=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/*[local-name()="shortVersionString"])' "$work/appcast.xml" 2>/dev/null || true)
                enc_sig=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@*[local-name()="edSignature"])' "$work/appcast.xml" 2>/dev/null || true)
                enc_len=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@length)' "$work/appcast.xml" 2>/dev/null || true)
                enc_bundle=$(xmllint --nonet --xpath 'string(/rss/channel/*[local-name()="bundleIdentifier"])' "$work/appcast.xml" 2>/dev/null || true)
                if [[ "$enc_url" == "$expected_r2_url" && "$enc_ver" == "$version" && -n "$enc_sig" && "$enc_len" =~ ^[1-9][0-9]*$ ]]; then
                    if [[ -n "$enc_bundle" && "$enc_bundle" != "$MODA_BUNDLE_ID" ]]; then
                        echo "R2 appcast.xml bundleIdentifier 不匹配：预期=${MODA_BUNDLE_ID} 实际=${enc_bundle}" >&2
                        return 1
                    fi
                    echo "$url → appcast.xml（R2 版，${final_url}），enclosure=${enc_url}，length=${enc_len}"
                    return 0
                fi
            fi
        fi
        if (( attempt < 9 )); then sleep 20; fi
    done
    echo "未能从 $url 取得有效的 R2 appcast.xml（${tag}）。" >&2
    return 1
}

if [[ "$is_github_feed" == true ]]; then
    check_download "$feed" appcast.xml "$feed_host"
else
    check_r2_feed "$feed"
fi

url=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$work/appcast.xml")
if [[ "$url" != "$expected_r2_url" && ( -z "$expected_gh_url" || "$url" != "$expected_gh_url" ) ]]; then
    echo "appcast.xml enclosure URL 不匹配预期（GitHub: ${expected_gh_url:-N/A} 或 R2: ${expected_r2_url}）：${url}" >&2
    exit 1
fi
check_download "$url" "$dmg"

if [[ "$is_github_feed" == false ]]; then
    enc_len=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@length)' "$work/appcast.xml")
    actual_dmg_size=$(file_size_bytes "$work/$dmg")
    if [[ "$enc_len" != "$actual_dmg_size" ]]; then
        echo "R2 appcast.xml enclosure length 与 DMG 实际大小不一致：xml=${enc_len} actual=${actual_dmg_size}" >&2
        exit 1
    fi
fi

if [[ -n "${MODA_EXTRA_DOWNLOAD_URLS:-}" ]]; then
    while IFS= read -r line; do
        for extra_url in $line; do
            [[ -n "$extra_url" ]] && check_download "$extra_url" "$dmg"
        done
    done <<< "$MODA_EXTRA_DOWNLOAD_URLS"
fi
