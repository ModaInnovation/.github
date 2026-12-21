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
public_ed_key=$(plutil -extract SUPublicEDKey raw "$MODA_INFO_PLIST" 2>/dev/null || true)
if [[ -z "$public_ed_key" ]]; then
    echo "缺少 SUPublicEDKey：$MODA_INFO_PLIST" >&2
    exit 1
fi

assets=$(gh release view "$tag" --json assets)
unset GH_TOKEN
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

command -v python3 >/dev/null 2>&1 || { echo "缺少 python3。" >&2; exit 1; }
command -v swift >/dev/null 2>&1 || { echo "缺少 swift（Ed25519 验签所需）。" >&2; exit 1; }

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

verify_feed_ed25519() {
    local pub_b64=$1 xml_path=$2
    swift -e 'import Foundation
import CryptoKit

let pubB64 = CommandLine.arguments[1]
let xmlPath = CommandLine.arguments[2]

guard let pubData = Data(base64Encoded: pubB64), pubData.count == 32 else {
    fputs("无效的 SUPublicEDKey（须为 32 字节 Base64 Ed25519 公钥）。\n", stderr)
    exit(1)
}
let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
let xmlData = try Data(contentsOf: URL(fileURLWithPath: xmlPath))

let marker = Data("<!-- sparkle-signatures:".utf8)
guard let range = xmlData.range(of: marker, options: .backwards) else {
    fputs("appcast.xml 缺少 sparkle-signatures 全量 feed 签名块。\n", stderr)
    exit(1)
}

let prefix = xmlData[..<range.lowerBound]
let suffix = xmlData[range.lowerBound...]
guard let comment = String(data: suffix, encoding: .utf8),
      let endRange = comment.range(of: "-->") else {
    fputs("appcast.xml 的 sparkle-signatures 注释格式无效。\n", stderr)
    exit(1)
}

let trailing = comment[endRange.upperBound...]
guard trailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
    fputs("appcast.xml 的 sparkle-signatures 末尾存在未签名附加内容。\n", stderr)
    exit(1)
}

let body = String(comment[..<endRange.lowerBound])
var sigB64: String?
var declaredLength: Int?
for rawLine in body.components(separatedBy: .newlines) {
    let line = rawLine.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("edSignature:") {
        if sigB64 != nil {
            fputs("appcast.xml 的 sparkle-signatures 包含重复的 edSignature 字段。\n", stderr)
            exit(1)
        }
        sigB64 = String(line.dropFirst("edSignature:".count)).trimmingCharacters(in: .whitespaces)
    } else if line.hasPrefix("length:") {
        if declaredLength != nil {
            fputs("appcast.xml 的 sparkle-signatures 包含重复的 length 字段。\n", stderr)
            exit(1)
        }
        declaredLength = Int(String(line.dropFirst("length:".count)).trimmingCharacters(in: .whitespaces))
    }
}

guard let sigStr = sigB64, let sigData = Data(base64Encoded: sigStr), sigData.count == 64 else {
    fputs("appcast.xml 缺少有效的 64 字节 Ed25519 feed 签名。\n", stderr)
    exit(1)
}
guard let expectedLen = declaredLength, expectedLen == prefix.count else {
    fputs("appcast.xml 签名长度字段与实际正文字节数不匹配。\n", stderr)
    exit(1)
}
guard pubKey.isValidSignature(sigData, for: prefix) else {
    fputs("appcast.xml 的 Ed25519 feed 签名校验失败。\n", stderr)
    exit(1)
}' "$pub_b64" "$xml_path"
}

verify_file_ed25519() {
    local pub_b64=$1 file_path=$2 sig_b64=$3
    swift -e 'import Foundation
import CryptoKit

let pubB64 = CommandLine.arguments[1]
let filePath = CommandLine.arguments[2]
let sigB64 = CommandLine.arguments[3]

guard let pubData = Data(base64Encoded: pubB64), pubData.count == 32 else {
    fputs("无效的 SUPublicEDKey（须为 32 字节 Base64 Ed25519 公钥）。\n", stderr)
    exit(1)
}
guard let sigData = Data(base64Encoded: sigB64), sigData.count == 64 else {
    fputs("无效的 enclosure sparkle:edSignature（须为 64 字节 Base64 Ed25519 签名）。\n", stderr)
    exit(1)
}
let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
let fileData = try Data(contentsOf: URL(fileURLWithPath: filePath), options: .mappedIfSafe)
guard pubKey.isValidSignature(sigData, for: fileData) else {
    fputs("DMG enclosure 的 sparkle:edSignature Ed25519 验签失败。\n", stderr)
    exit(1)
}' "$pub_b64" "$file_path" "$sig_b64"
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
expected_custom_url=""
is_github_feed=false
if [[ "$feed_host" == "github.com" && "$feed" == */latest/download/appcast.xml ]]; then
    is_github_feed=true
    expected_gh_url="${feed%/latest/download/appcast.xml}/download/$tag/$dmg"
elif [[ "$feed_host" == "modainnovation.com" ]]; then
    if [[ -n "${GITHUB_REPOSITORY:-${GH_REPO:-}}" ]]; then
        repo_full="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
        expected_gh_url="https://github.com/${repo_full}/releases/download/${tag}/${encoded_dmg}"
    fi
    if [[ "$feed" == */latest/download/appcast.xml ]]; then
        expected_custom_url="${feed%/latest/download/appcast.xml}/download/${tag}/${encoded_dmg}"
    fi
fi

is_expected_enclosure_url() {
    local candidate=$1
    [[ "$candidate" == "$expected_r2_url" ]] && return 0
    [[ -n "$expected_gh_url" && "$candidate" == "$expected_gh_url" ]] && return 0
    [[ -n "$expected_custom_url" && "$candidate" == "$expected_custom_url" ]] && return 0
    return 1
}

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

# 校验 R2 版（或自定义更新源）appcast.xml：验证 XML 结构、bundleIdentifier、版本、
# enclosure URL 与使用 SUPublicEDKey 对整份 feed 的真实 Ed25519 密码学签名。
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
                if is_expected_enclosure_url "$enc_url" && [[ "$enc_ver" == "$version" && -n "$enc_sig" && "$enc_len" =~ ^[1-9][0-9]*$ ]]; then
                    if [[ -z "$enc_bundle" || "$enc_bundle" != "$MODA_BUNDLE_ID" ]]; then
                        echo "R2 appcast.xml bundleIdentifier 缺失或不匹配：预期=${MODA_BUNDLE_ID} 实际=${enc_bundle:-<empty>}" >&2
                        return 1
                    fi
                    if ! verify_feed_ed25519 "$public_ed_key" "$work/appcast.xml"; then
                        echo "R2 appcast.xml Ed25519 feed 验签失败：$url" >&2
                        return 1
                    fi
                    echo "$url → appcast.xml（已通过 Ed25519 验签，${final_url}），enclosure=${enc_url}，length=${enc_len}"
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
    gh_bundle=$(xmllint --nonet --xpath 'string(/rss/channel/*[local-name()="bundleIdentifier"])' "$work/appcast.xml" 2>/dev/null || true)
    if [[ -z "$gh_bundle" || "$gh_bundle" != "$MODA_BUNDLE_ID" ]]; then
        echo "GitHub appcast.xml bundleIdentifier 缺失或不匹配：预期=${MODA_BUNDLE_ID} 实际=${gh_bundle:-<empty>}" >&2
        exit 1
    fi
    verify_feed_ed25519 "$public_ed_key" "$work/appcast.xml"
else
    check_r2_feed "$feed"
fi

url=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$work/appcast.xml")
if ! is_expected_enclosure_url "$url"; then
    echo "appcast.xml enclosure URL 不匹配预期（GitHub: ${expected_gh_url:-N/A}，官网: ${expected_custom_url:-N/A} 或 R2: ${expected_r2_url}）：${url}" >&2
    exit 1
fi
check_download "$url" "$dmg"

enc_sig=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@*[local-name()="edSignature"])' "$work/appcast.xml")
if [[ -z "$enc_sig" ]]; then
    echo "appcast.xml enclosure 缺少 sparkle:edSignature。" >&2
    exit 1
fi
verify_file_ed25519 "$public_ed_key" "$work/$dmg" "$enc_sig"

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
        extra_urls=()
        read -ra extra_urls <<< "$line" || true
        for extra_url in ${extra_urls[@]+"${extra_urls[@]}"}; do
            [[ -n "$extra_url" ]] && check_download "$extra_url" "$dmg"
        done
    done <<< "$MODA_EXTRA_DOWNLOAD_URLS"
fi
