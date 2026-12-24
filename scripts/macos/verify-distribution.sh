#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

tag=${1:?请提供已发布的版本标签}
version="${tag#v}"
dmg="${MODA_APP_NAME}-${version}-arm64.dmg"
feed=$(moda_plist_get SUFeedURL "$MODA_INFO_PLIST")
public_ed_key=$(moda_plist_get SUPublicEDKey "$MODA_INFO_PLIST" 2>/dev/null || true)
if [[ -z "$public_ed_key" ]]; then
    echo "缺少 SUPublicEDKey：$MODA_INFO_PLIST" >&2
    exit 1
fi

assets=$(gh release view "$tag" --json assets)
unset GH_TOKEN
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

has_openssl_ed25519() {
    local help_out
    command -v openssl >/dev/null 2>&1 || return 1
    help_out=$(openssl pkeyutl -help 2>&1 || true)
    [[ "$help_out" == *"-rawin"* ]]
}

command -v python3 >/dev/null 2>&1 || { echo "缺少 python3。" >&2; exit 1; }
if ! has_openssl_ed25519 && ! command -v swift >/dev/null 2>&1; then
    echo "缺少支持 Ed25519 的 openssl (-rawin) 或 swift（Ed25519 验签所需）。" >&2
    exit 1
fi

compute_sha256() {
    local path=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$path" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$path" | awk '{print tolower($1)}'
    else
        echo "缺少 sha256sum 或 shasum。" >&2
        return 1
    fi
}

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

appcast_xml_field() {
    local xml_path=$1 field=$2
    python3 - "$xml_path" "$field" <<'PY'
import sys
import xml.etree.ElementTree as ET

xml_path, field = sys.argv[1:3]
with open(xml_path, "r", encoding="utf-8") as fh:
    raw = fh.read()
upper = raw.upper()
if "<!DOCTYPE" in upper or "<!ENTITY" in upper:
    print("appcast.xml 拒绝包含 DOCTYPE 或 ENTITY 声明。", file=sys.stderr)
    raise SystemExit(2)
try:
    root = ET.fromstring(raw)
except ET.ParseError as exc:
    print(f"appcast.xml XML 解析失败：{exc}", file=sys.stderr)
    raise SystemExit(1)

def local_name(tag_or_attr: str) -> str:
    return tag_or_attr.rsplit("}", 1)[-1]

if local_name(root.tag) != "rss":
    raise SystemExit(1)
channel = next((child for child in root if local_name(child.tag) == "channel"), None)
if channel is None:
    raise SystemExit(1)

if field == "bundleIdentifier":
    elem = next((child for child in channel if local_name(child.tag) == "bundleIdentifier"), None)
    print((elem.text or "") if elem is not None else "", end="")
    raise SystemExit(0)

first_item = next((child for child in channel if local_name(child.tag) == "item"), None)
if first_item is None:
    raise SystemExit(0)

if field == "shortVersionString":
    elem = next((child for child in first_item if local_name(child.tag) == "shortVersionString"), None)
    print((elem.text or "") if elem is not None else "", end="")
elif field == "enclosure_url":
    enc = next((child for child in first_item if local_name(child.tag) == "enclosure"), None)
    print(enc.attrib.get("url", "") if enc is not None else "", end="")
elif field == "enclosure_length":
    enc = next((child for child in first_item if local_name(child.tag) == "enclosure"), None)
    print(enc.attrib.get("length", "") if enc is not None else "", end="")
elif field == "enclosure_edSignature":
    enc = next((child for child in first_item if local_name(child.tag) == "enclosure"), None)
    if enc is None:
        raise SystemExit(0)
    val = next((v for k, v in enc.attrib.items() if local_name(k) == "edSignature"), "")
    print(val, end="")
else:
    raise SystemExit(f"未知 XML 字段：{field}")
PY
}

verify_raw_ed25519() {
    local pub_b64=$1 data_file=$2 sig_b64=$3
    if has_openssl_ed25519; then
        local vtmp rc=0
        vtmp=$(mktemp -d "$work/ed25519.XXXXXX")
        if ! python3 - "$pub_b64" "$sig_b64" "$vtmp/pub.pem" "$vtmp/sig.bin" <<'PY'
import base64
import sys

pub_b64, sig_b64, pem_path, sig_path = sys.argv[1:5]
try:
    pub_raw = base64.b64decode(pub_b64, validate=True)
except Exception:
    raise SystemExit("无效的 SUPublicEDKey（须为 32 字节 Base64 Ed25519 公钥）。")
if len(pub_raw) != 32:
    raise SystemExit("无效的 SUPublicEDKey（须为 32 字节 Base64 Ed25519 公钥）。")
try:
    sig_raw = base64.b64decode(sig_b64, validate=True)
except Exception:
    raise SystemExit("无效的 Ed25519 签名（须为 64 字节 Base64）。")
if len(sig_raw) != 64:
    raise SystemExit("无效的 Ed25519 签名（须为 64 字节 Base64）。")

spki_der = bytes.fromhex("302a300506032b6570032100") + pub_raw
pem = "-----BEGIN PUBLIC KEY-----\n" + base64.b64encode(spki_der).decode("ascii") + "\n-----END PUBLIC KEY-----\n"
with open(pem_path, "w", encoding="ascii") as fh:
    fh.write(pem)
with open(sig_path, "wb") as fh:
    fh.write(sig_raw)
PY
        then
            rm -rf -- "$vtmp"
            return 1
        fi
        openssl pkeyutl -verify -rawin -pubin -inkey "$vtmp/pub.pem" -in "$data_file" -sigfile "$vtmp/sig.bin" >/dev/null 2>&1 || rc=$?
        rm -rf -- "$vtmp"
        if (( rc != 0 )); then
            echo "Ed25519 验签失败。" >&2
            return 1
        fi
        return 0
    fi

    swift -e 'import Foundation
import CryptoKit

let pubB64 = CommandLine.arguments[1]
let dataPath = CommandLine.arguments[2]
let sigB64 = CommandLine.arguments[3]

guard let pubData = Data(base64Encoded: pubB64), pubData.count == 32 else {
    fputs("无效的 SUPublicEDKey（须为 32 字节 Base64 Ed25519 公钥）。\n", stderr)
    exit(1)
}
guard let sigData = Data(base64Encoded: sigB64), sigData.count == 64 else {
    fputs("无效的 Ed25519 签名（须为 64 字节 Base64）。\n", stderr)
    exit(1)
}
let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
let payloadData = try Data(contentsOf: URL(fileURLWithPath: dataPath), options: .mappedIfSafe)
guard pubKey.isValidSignature(sigData, for: payloadData) else {
    fputs("Ed25519 验签失败。\n", stderr)
    exit(1)
}' "$pub_b64" "$data_file" "$sig_b64"
}

verify_feed_ed25519() {
    local pub_b64=$1 xml_path=$2 ftmp sig_b64 rc=0
    ftmp=$(mktemp -d "$work/feed-sig.XXXXXX")
    if ! sig_b64=$(python3 - "$xml_path" "$ftmp/prefix.bin" <<'PY'
import base64
import sys

xml_path, prefix_path = sys.argv[1:3]
with open(xml_path, "rb") as fh:
    xml_data = fh.read()

marker = b"<!-- sparkle-signatures:"
idx = xml_data.rfind(marker)
if idx < 0:
    raise SystemExit("appcast.xml 缺少 sparkle-signatures 全量 feed 签名块。")

prefix = xml_data[:idx]
try:
    comment = xml_data[idx:].decode("utf-8")
except UnicodeDecodeError:
    raise SystemExit("appcast.xml 的 sparkle-signatures 注释编码无效。")

end_idx = comment.find("-->")
if end_idx < 0:
    raise SystemExit("appcast.xml 的 sparkle-signatures 注释格式无效。")

if comment[end_idx + 3 :].strip():
    raise SystemExit("appcast.xml 的 sparkle-signatures 末尾存在未签名附加内容。")

sig_b64 = None
declared_len = None
for raw_line in comment[:end_idx].splitlines():
    line = raw_line.strip()
    if line.startswith("edSignature:"):
        if sig_b64 is not None:
            raise SystemExit("appcast.xml 的 sparkle-signatures 包含重复的 edSignature 字段。")
        sig_b64 = line[len("edSignature:") :].strip()
    elif line.startswith("length:"):
        if declared_len is not None:
            raise SystemExit("appcast.xml 的 sparkle-signatures 包含重复的 length 字段。")
        try:
            declared_len = int(line[len("length:") :].strip())
        except ValueError:
            raise SystemExit("appcast.xml 的 sparkle-signatures 包含无效的 length 字段。")

if not sig_b64:
    raise SystemExit("appcast.xml 缺少有效的 64 字节 Ed25519 feed 签名。")
try:
    sig_raw = base64.b64decode(sig_b64, validate=True)
except Exception:
    raise SystemExit("appcast.xml 缺少有效的 64 字节 Ed25519 feed 签名。")
if len(sig_raw) != 64:
    raise SystemExit("appcast.xml 缺少有效的 64 字节 Ed25519 feed 签名。")

if declared_len is None or declared_len != len(prefix):
    raise SystemExit("appcast.xml 签名长度字段与实际正文字节数不匹配。")

with open(prefix_path, "wb") as fh:
    fh.write(prefix)
print(sig_b64, end="")
PY
    ); then
        rm -rf -- "$ftmp"
        return 1
    fi
    verify_raw_ed25519 "$pub_b64" "$ftmp/prefix.bin" "$sig_b64" || rc=$?
    rm -rf -- "$ftmp"
    return "$rc"
}

verify_file_ed25519() {
    local pub_b64=$1 file_path=$2 sig_b64=$3
    verify_raw_ed25519 "$pub_b64" "$file_path" "$sig_b64"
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
            actual="sha256:$(compute_sha256 "$work/$name")"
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
            xml_rc=0
            enc_url=$(appcast_xml_field "$work/appcast.xml" enclosure_url) || xml_rc=$?
            if (( xml_rc == 2 )); then
                echo "R2 appcast.xml 包含被拒绝的 DOCTYPE/ENTITY 声明：$url" >&2
                return 1
            fi
            if (( xml_rc == 0 )); then
                enc_ver=$(appcast_xml_field "$work/appcast.xml" shortVersionString 2>/dev/null || true)
                enc_sig=$(appcast_xml_field "$work/appcast.xml" enclosure_edSignature 2>/dev/null || true)
                enc_len=$(appcast_xml_field "$work/appcast.xml" enclosure_length 2>/dev/null || true)
                enc_bundle=$(appcast_xml_field "$work/appcast.xml" bundleIdentifier 2>/dev/null || true)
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
    gh_bundle_rc=0
    gh_bundle=$(appcast_xml_field "$work/appcast.xml" bundleIdentifier) || gh_bundle_rc=$?
    if (( gh_bundle_rc != 0 )); then
        exit 1
    fi
    if [[ -z "$gh_bundle" || "$gh_bundle" != "$MODA_BUNDLE_ID" ]]; then
        echo "GitHub appcast.xml bundleIdentifier 缺失或不匹配：预期=${MODA_BUNDLE_ID} 实际=${gh_bundle:-<empty>}" >&2
        exit 1
    fi
    verify_feed_ed25519 "$public_ed_key" "$work/appcast.xml"
else
    check_r2_feed "$feed"
fi

url=$(appcast_xml_field "$work/appcast.xml" enclosure_url)
if ! is_expected_enclosure_url "$url"; then
    echo "appcast.xml enclosure URL 不匹配预期（GitHub: ${expected_gh_url:-N/A}，官网: ${expected_custom_url:-N/A} 或 R2: ${expected_r2_url}）：${url}" >&2
    exit 1
fi
check_download "$url" "$dmg"

enc_sig=$(appcast_xml_field "$work/appcast.xml" enclosure_edSignature)
if [[ -z "$enc_sig" ]]; then
    echo "appcast.xml enclosure 缺少 sparkle:edSignature。" >&2
    exit 1
fi
verify_file_ed25519 "$public_ed_key" "$work/$dmg" "$enc_sig"

if [[ "$is_github_feed" == false ]]; then
    enc_len=$(appcast_xml_field "$work/appcast.xml" enclosure_length)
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
