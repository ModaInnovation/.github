#!/bin/bash
set -euo pipefail
umask 077

# 将 macOS Release 产物按统一 R2 对象契约同步上传至 Cloudflare R2。
# 支持两种认证上传模式（代理模式优先）：
#   - 上传代理模式（推荐）：设置 MODA_R2_UPLOAD_TOKEN，按应用前缀隔离经上传代理写入
#   - Cloudflare R2 REST API 直传模式（向后兼容）：未设置 MODA_R2_UPLOAD_TOKEN 且提供
#     CLOUDFLARE_ACCOUNT_ID + CLOUDFLARE_R2_API_TOKEN（或 CLOUDFLARE_API_TOKEN）
# 上传顺序严格保证原子性（latest.json 始终最后上传）：
#   1. <slug>/<tag>/<dmg_filename>
#   2. <slug>/<tag>/<dmg_filename>.sha256
#   3. <slug>/appcast.xml（若存在）
#   4. <slug>/latest.json

DEFAULT_R2_BUCKET="moda-releases"
DEFAULT_R2_PUBLIC_BASE_URL="https://dl.modainnovation.com"
DEFAULT_CLOUDFLARE_API_BASE_URL="https://api.cloudflare.com/client/v4"
DEFAULT_UPLOAD_PROXY_URL="https://notify.modainnovation.com/internal/r2"
MAX_R2_REST_BYTES=314572800 # 单文件上限 300 MiB
MAX_ERROR_BODY_BYTES=500

IMMUTABLE_CACHE_CONTROL="public, max-age=31536000, immutable"
POINTER_CACHE_CONTROL="public, max-age=60, stale-while-revalidate=300"

usage() {
    cat <<'EOF'
用法: upload-r2-release.sh --tag <tag> --dmg <path> [选项]

认证模式（代理模式优先）:
  代理模式（推荐）:  MODA_R2_UPLOAD_TOKEN（代理基址锁定为 https://notify.modainnovation.com/internal/r2）
  直传模式（兼容）:  CLOUDFLARE_ACCOUNT_ID + CLOUDFLARE_R2_API_TOKEN（或 CLOUDFLARE_API_TOKEN）

选项:
  --bucket <name>           R2 桶名（直传模式，默认: $R2_BUCKET 或 moda-releases）
  --public-base-url <url>   公网下载基址（默认: $R2_PUBLIC_BASE_URL 或 https://dl.modainnovation.com）
  --slug <slug>             应用 slug（默认: $R2_APP_SLUG、仓库名小写或 $MODA_APP_SLUG）
  --tag <tag>               发布标签，如 v0.17.1（默认: $RELEASE_TAG 或 $GITHUB_REF_NAME）
  --dmg <path>              DMG 安装包路径（默认: $R2_DMG_PATH）
  --sha256-file <path>      可选：已生成的 .sha256 文件（未指定时自动检测 <dmg>.sha256 或生成）
  --appcast <path>          可选：appcast.xml 路径（未指定时自动检测同目录 appcast.xml）
  --published-at <iso8601>  可选：发布时间 UTC ISO-8601（默认当前 UTC 时间）
  --staging-dir <dir>       可选：保留生成/改写后的元数据文件目录
  --proxy-url <url>         可选：R2 上传代理基址（默认: $MODA_R2_UPLOAD_PROXY_URL 或 https://notify.modainnovation.com/internal/r2）
  --api-base-url <url>      可选：Cloudflare API 基址（直传模式，默认: https://api.cloudflare.com/client/v4）
  --r2-only                 R2-only / 私有仓模式：强校验预签名 R2 appcast（禁 GitHub URL）并默认开启公网校验
  --verify-public           上传后校验公网 HTTP 200 与内容可读（DMG/.sha256 在指针前校验，随后校验 appcast 与 latest.json）
  --no-verify-public        关闭 --r2-only 默认开启的公网校验
  --no-overwrite-immutable  上传前校验不可变 DMG/.sha256 公网返回 HTTP 404，拒绝覆盖已发布版本
  --skip-appcast            跳过上传 appcast.xml（如预发布版本）
  --skip-latest             跳过上传 latest.json（如预发布版本）
  --dry-run                 仅校验输入、生成元数据并打印上传计划，不实际上传
  -h, --help                显示帮助
EOF
}

die() {
    echo "错误：$*" >&2
    exit 1
}

print_truncated_error_body() {
    local path=$1 size
    [[ -s "$path" ]] || return 0
    size=$(file_size_bytes "$path")
    head -c "$MAX_ERROR_BODY_BYTES" "$path" >&2
    if (( size > MAX_ERROR_BODY_BYTES )); then
        printf '\n...（响应体已截断，仅显示前 %d / %d 字节）\n' "$MAX_ERROR_BODY_BYTES" "$size" >&2
    else
        echo >&2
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

compute_sha256() {
    local path=$1
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$path" | awk '{print tolower($1)}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$path" | awk '{print tolower($1)}'
    else
        die "缺少 shasum 或 sha256sum 工具。"
    fi
}

# 逐段进行 RFC 3986 编码，保留路径分隔符 '/' 不转义为 '%2F'。
encode_object_key() {
    jq -rn --arg key "$1" '$key | split("/") | map(@uri) | join("/")'
}

is_loopback_test_enabled() {
    [[ "${MODA_R2_TEST_ALLOW_LOOPBACK_API:-}" == "1" || "${MODA_R2_TEST_ALLOW_LOOPBACK_API:-}" == "true" ]]
}

is_proxy_loopback_url() {
    [[ "$1" =~ ^http://127\.0\.0\.1:[0-9]+(/[^[:space:]#?]*)?$ && "${1#http://}" != *"//"* && "$1" != */ ]]
}

bucket="${R2_BUCKET:-$DEFAULT_R2_BUCKET}"
public_base_url="${R2_PUBLIC_BASE_URL:-$DEFAULT_R2_PUBLIC_BASE_URL}"
api_base_url="${CLOUDFLARE_API_BASE_URL:-$DEFAULT_CLOUDFLARE_API_BASE_URL}"
proxy_url="${MODA_R2_UPLOAD_PROXY_URL:-$DEFAULT_UPLOAD_PROXY_URL}"
slug="${R2_APP_SLUG:-}"
tag="${RELEASE_TAG:-${GITHUB_REF_NAME:-}}"
dmg_path="${R2_DMG_PATH:-}"
sha256_file="${R2_SHA256_FILE:-}"
appcast_path="${R2_APPCAST_PATH:-}"
appcast_explicit=false
published_at="${R2_PUBLISHED_AT:-}"
staging_dir=""
dry_run=false
r2_only=false
verify_public=""
no_overwrite_immutable=false
skip_appcast=false
skip_latest=false
verify_attempts="${R2_VERIFY_ATTEMPTS:-5}"
verify_delay="${R2_VERIFY_DELAY_SECONDS:-2}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bucket) bucket=${2:?缺少 --bucket 参数}; shift 2 ;;
        --public-base-url) public_base_url=${2:?缺少 --public-base-url 参数}; shift 2 ;;
        --slug) slug=${2:?缺少 --slug 参数}; shift 2 ;;
        --tag) tag=${2:?缺少 --tag 参数}; shift 2 ;;
        --dmg) dmg_path=${2:?缺少 --dmg 参数}; shift 2 ;;
        --sha256-file) sha256_file=${2:?缺少 --sha256-file 参数}; shift 2 ;;
        --appcast) appcast_path=${2:?缺少 --appcast 参数}; appcast_explicit=true; shift 2 ;;
        --published-at) published_at=${2:?缺少 --published-at 参数}; shift 2 ;;
        --staging-dir) staging_dir=${2:?缺少 --staging-dir 参数}; shift 2 ;;
        --proxy-url) proxy_url=${2:?缺少 --proxy-url 参数}; shift 2 ;;
        --api-base-url) api_base_url=${2:?缺少 --api-base-url 参数}; shift 2 ;;
        --r2-only) r2_only=true; shift ;;
        --verify-public) verify_public=true; shift ;;
        --no-verify-public) verify_public=false; shift ;;
        --no-overwrite-immutable) no_overwrite_immutable=true; shift ;;
        --skip-appcast) skip_appcast=true; shift ;;
        --skip-latest) skip_latest=true; shift ;;
        --dry-run) dry_run=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

if [[ -z "$verify_public" ]]; then
    if [[ "$r2_only" == true ]]; then
        verify_public=true
    else
        verify_public=false
    fi
fi
[[ "$verify_attempts" =~ ^[1-9][0-9]*$ ]] || die "R2_VERIFY_ATTEMPTS 必须为正整数：$verify_attempts"
[[ "$verify_delay" =~ ^[0-9]+$ ]] || die "R2_VERIFY_DELAY_SECONDS 必须为非负整数：$verify_delay"

public_base_url="${public_base_url%/}"
api_base_url="${api_base_url%/}"
proxy_url="${proxy_url%/}"

[[ "$public_base_url" =~ ^https://[^[:space:]]+$ ]] || die "无效的公网基址（必须以 https:// 开头）：$public_base_url"
[[ "$bucket" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || die "无效的 R2 桶名：$bucket"

# 严格锁定 R2 上传代理基址：始终拒绝任意外部域名，回环仅在显式设置 MODA_R2_TEST_ALLOW_LOOPBACK_API=1/true 时允许 http://127.0.0.1:<port>/...
if [[ "$proxy_url" != "$DEFAULT_UPLOAD_PROXY_URL" ]]; then
    if is_proxy_loopback_url "$proxy_url" && is_loopback_test_enabled; then
        :
    else
        die "无效的 R2 上传代理基址（仅允许精确值 ${DEFAULT_UPLOAD_PROXY_URL}；本地测试回环 http://127.0.0.1:<port>/... 必须显式设置 MODA_R2_TEST_ALLOW_LOOPBACK_API=1）：$proxy_url"
    fi
fi

if [[ ! "$api_base_url" =~ ^https://[^[:space:]]+$ ]]; then
    if [[ ! "$api_base_url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$ ]]; then
        die "无效的 API 基址（仅允许 https:// 或本地回环地址）：$api_base_url"
    fi
fi

if [[ "${GITHUB_ACTIONS:-}" == "true" && "$api_base_url" != "$DEFAULT_CLOUDFLARE_API_BASE_URL" ]]; then
    if is_loopback_test_enabled && [[ "$api_base_url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$ ]]; then
        :
    else
        die "在 GitHub Actions 环境中禁止使用非官方 Cloudflare API 基址（必须为 ${DEFAULT_CLOUDFLARE_API_BASE_URL}）：$api_base_url"
    fi
fi

if [[ -z "$slug" ]]; then
    repo_source="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
    if [[ -n "$repo_source" ]]; then
        slug="${repo_source#*/}"
    elif [[ -n "${MODA_APP_SLUG:-}" ]]; then
        slug="$MODA_APP_SLUG"
    fi
fi
slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
[[ -n "$slug" ]] || die "缺少应用 slug（请通过 --slug、R2_APP_SLUG 或 GITHUB_REPOSITORY 提供）。"
[[ "$slug" =~ ^[a-z0-9][a-z0-9._-]*$ && "$slug" != *".."* ]] || die "无效的应用 slug：$slug"

[[ -n "$tag" ]] || die "缺少发布标签（请通过 --tag 或 RELEASE_TAG 提供）。"
[[ "$tag" != "." && "$tag" != *"/"* && "$tag" != *".."* && ! "$tag" =~ [[:space:]] ]] || die "无效的发布标签：$tag"
version="${tag#v}"
[[ -n "$version" ]] || die "发布标签去掉 v 前缀后版本为空：$tag"

[[ -n "$dmg_path" && -f "$dmg_path" ]] || die "未找到 DMG 安装包：${dmg_path:-<empty>}"
dmg_filename="$(basename "$dmg_path")"
dmg_size=$(file_size_bytes "$dmg_path")
[[ "$dmg_size" =~ ^[1-9][0-9]*$ ]] || die "DMG 文件大小必须为正整数：$dmg_size"
(( dmg_size <= MAX_R2_REST_BYTES )) || die "DMG 大小超过 Cloudflare R2 REST API 单文件限制（300 MiB）：${dmg_size} bytes"
dmg_sha256=$(compute_sha256 "$dmg_path")
[[ "$dmg_sha256" =~ ^[0-9a-f]{64}$ ]] || die "DMG SHA-256 格式无效：$dmg_sha256"

if [[ -z "$published_at" ]]; then
    published_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
fi
[[ "$published_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$ ]] \
    || die "publishedAt 必须为 UTC ISO-8601 格式（如 2026-12-21T10:00:00Z）：$published_at"

command -v jq >/dev/null 2>&1 || die "缺少 jq。"

upload_proxy_token="${MODA_R2_UPLOAD_TOKEN:-}"
upload_mode="direct"
if [[ -n "$upload_proxy_token" ]]; then
    upload_mode="proxy"
    [[ "$upload_proxy_token" != *$'\r'* && "$upload_proxy_token" != *$'\n'* ]] || die "MODA_R2_UPLOAD_TOKEN 包含非法换行符。"
fi

if [[ "$dry_run" == false ]]; then
    if [[ "$upload_mode" == "direct" ]]; then
        account_id="${CLOUDFLARE_ACCOUNT_ID:-}"
        api_token="${CLOUDFLARE_R2_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
        [[ -n "$account_id" ]] || die "缺少环境变量 MODA_R2_UPLOAD_TOKEN（推荐）或 CLOUDFLARE_ACCOUNT_ID。"
        [[ "$account_id" =~ ^[0-9a-fA-F]{32}$ ]] || die "CLOUDFLARE_ACCOUNT_ID 格式无效（应为 32 位十六进制）。"
        [[ -n "$api_token" ]] || die "缺少环境变量 MODA_R2_UPLOAD_TOKEN（推荐）或 CLOUDFLARE_R2_API_TOKEN（兼容变量 CLOUDFLARE_API_TOKEN）。"
        [[ "$api_token" != *$'\r'* && "$api_token" != *$'\n'* ]] || die "CLOUDFLARE_R2_API_TOKEN 包含非法换行符。"
    fi
    command -v curl >/dev/null 2>&1 || die "缺少 curl。"
fi

tmp_dir=$(mktemp -d)
cleanup() {
    rm -rf -- "$tmp_dir"
}
trap cleanup EXIT

if [[ -n "$staging_dir" ]]; then
    mkdir -p "$staging_dir"
    work_dir="$staging_dir"
else
    work_dir="$tmp_dir"
fi

# 1. 准备 .sha256 校验文件（若已有则校验一致后直接复用，否则自动生成）。
dmg_dir="$(dirname "$dmg_path")"
if [[ -n "$sha256_file" ]]; then
    [[ -f "$sha256_file" ]] || die "未找到指定的 SHA-256 校验文件：$sha256_file"
    upload_sha256_path="$sha256_file"
elif [[ -f "${dmg_path}.sha256" ]]; then
    upload_sha256_path="${dmg_path}.sha256"
else
    upload_sha256_path="${work_dir}/${dmg_filename}.sha256"
    printf '%s  %s\n' "$dmg_sha256" "$dmg_filename" > "$upload_sha256_path"
fi

recorded_sha256=$(awk 'NR==1 {print tolower($1)}' "$upload_sha256_path")
[[ "$recorded_sha256" =~ ^[0-9a-f]{64}$ ]] || die "SHA-256 校验文件首行格式无效：$upload_sha256_path"
[[ "$recorded_sha256" == "$dmg_sha256" ]] \
    || die "SHA-256 校验文件与 DMG 不一致：文件=${recorded_sha256}，实际=${dmg_sha256}"

# 2. 计算对象键与公网地址。
dmg_key="${slug}/${tag}/${dmg_filename}"
sha256_key="${dmg_key}.sha256"
appcast_key="${slug}/appcast.xml"
latest_key="${slug}/latest.json"

encoded_dmg_key="$(encode_object_key "$dmg_key")"
public_dmg_url="${public_base_url}/${encoded_dmg_key}"

# 3. 生成 latest.json。
latest_json_path="${work_dir}/latest.json"
jq -n \
    --arg app "$slug" \
    --arg tag "$tag" \
    --arg version "$version" \
    --arg asset "$dmg_filename" \
    --arg url "$public_dmg_url" \
    --arg sha256 "$dmg_sha256" \
    --argjson size "$dmg_size" \
    --arg publishedAt "$published_at" \
    '{app: $app, tag: $tag, version: $version, asset: $asset, url: $url, sha256: $sha256, size: $size, publishedAt: $publishedAt}' \
    > "$latest_json_path"

# 4. 校验或改写 appcast.xml 的 enclosure url（优先自动检测已预签名的 appcast-r2.xml）。
if [[ "$skip_appcast" == true ]]; then
    appcast_path=""
elif [[ "$appcast_explicit" == true ]]; then
    [[ -f "$appcast_path" ]] || die "未找到指定的 appcast.xml：$appcast_path"
elif [[ -z "$appcast_path" ]]; then
    if [[ -f "${dmg_dir}/appcast-r2.xml" ]]; then
        appcast_path="${dmg_dir}/appcast-r2.xml"
    elif [[ -f "${dmg_dir}/appcast.xml" ]]; then
        appcast_path="${dmg_dir}/appcast.xml"
    fi
fi

if [[ "$r2_only" == true && "$skip_appcast" == false && ( -z "$appcast_path" || ! -f "$appcast_path" ) ]]; then
    die "R2-only 模式必须提供已签名的 appcast.xml（可通过 --appcast 传入，或用 --skip-appcast 显式跳过）。"
fi

upload_appcast_path=""
if [[ -n "$appcast_path" && -f "$appcast_path" ]]; then
    command -v python3 >/dev/null 2>&1 || die "处理 appcast.xml 需要 python3。"
    upload_appcast_path="${work_dir}/appcast.xml"
    python3 - "$appcast_path" "$upload_appcast_path" "$public_dmg_url" "$version" "$dmg_filename" "$r2_only" <<'PY'
import posixpath
import re
import shutil
import sys
import urllib.parse
import xml.etree.ElementTree as ET
from xml.sax.saxutils import quoteattr

src_path, dst_path, new_url, target_version, dmg_filename, r2_only_str = sys.argv[1:7]
r2_only = r2_only_str == "true"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_SHORT_VERSION = f"{{{SPARKLE_NS}}}shortVersionString"
SPARKLE_ED_SIG = f"{{{SPARKLE_NS}}}edSignature"

with open(src_path, "r", encoding="utf-8") as fh:
    original = fh.read()

orig_root = ET.fromstring(original)
orig_items = orig_root.findall("./channel/item")
if not orig_items:
    raise SystemExit("appcast.xml 中未找到任何 <item>。")

def is_github_host(url: str) -> bool:
    host = (urllib.parse.urlsplit(url).hostname or "").lower().rstrip(".")
    return (
        host in ("github.com", "githubusercontent.com")
        or host.endswith(".github.com")
        or host.endswith(".githubusercontent.com")
    )

def item_enclosure_filename(item):
    enc = item.find("enclosure")
    if enc is None:
        return None
    url = enc.attrib.get("url", "")
    parsed = urllib.parse.urlparse(url)
    return urllib.parse.unquote(posixpath.basename(parsed.path))

def local_name(tag_or_attr):
    return tag_or_attr.split("}", 1)[-1]

def has_feed_signature(raw_xml, root):
    for elem in root.iter():
        ename = local_name(elem.tag)
        if ename != "enclosure":
            for attr in elem.attrib:
                if local_name(attr) in ("feedSignature", "edSignature"):
                    return True
        if ename in ("feedSignature", "edSignature"):
            return True
    for comment in re.findall(r"<!--(.*?)-->", raw_xml, re.DOTALL):
        lowered = comment.lower()
        if "feedsignature" in lowered or "edsignature" in lowered or ("sparkle" in lowered and "sig" in lowered):
            return True
    return False

target_idx = None
if len(orig_items) == 1:
    target_idx = 0
else:
    for idx, item in enumerate(orig_items):
        short_ver = item.findtext(SPARKLE_SHORT_VERSION)
        if short_ver is not None and short_ver.strip() == target_version:
            target_idx = idx
            break
    if target_idx is None:
        for idx, item in enumerate(orig_items):
            if item_enclosure_filename(item) == dmg_filename:
                target_idx = idx
                break
if target_idx is None:
    raise SystemExit(
        f"appcast.xml 包含多个 <item>，但未找到匹配版本 {target_version} 或文件 {dmg_filename} 的条目。"
    )

target_enc = orig_items[target_idx].find("enclosure")
if target_enc is None:
    raise SystemExit("目标 <item> 中未找到 <enclosure>。")

if r2_only:
    for idx, item in enumerate(orig_items, 1):
        enc = item.find("enclosure")
        enc_url = enc.attrib.get("url", "") if enc is not None else ""
        if is_github_host(enc_url):
            raise SystemExit(f"R2-only 模式严禁 appcast.xml 第 {idx} 个 <item> 指向 GitHub URL：{enc_url}")
    if not has_feed_signature(original, orig_root):
        raise SystemExit("R2-only 模式要求 appcast.xml 已完成 Sparkle 全量 feed Ed25519 签名。")
    if not target_enc.attrib.get(SPARKLE_ED_SIG):
        raise SystemExit("R2-only 模式要求目标 <enclosure> 包含 sparkle:edSignature。")
    if target_enc.attrib.get("url") != new_url:
        raise SystemExit(
            f"R2-only 模式要求 appcast.xml enclosure URL 已指向目标 R2 地址（期望={new_url}，实际={target_enc.attrib.get('url')}）。"
        )

# 已指向目标 R2 URL 时原样按字节复制，确保全量 feed Ed25519 签名绝不被破坏。
if target_enc.attrib.get("url") == new_url:
    shutil.copyfile(src_path, dst_path)
    raise SystemExit(0)

# 若需要改写 URL 但输入已包含 Sparkle 全量 feed 签名，拒绝静默篡改。
if has_feed_signature(original, orig_root):
    raise SystemExit(
        "拒绝改写已签名的 appcast.xml：修改 <enclosure url> 会破坏 Sparkle 全量 feed Ed25519 签名。"
        "请在签名阶段预生成并签名指向目标 R2 URL 的 appcast-r2.xml 后再传入。"
    )

item_matches = list(re.finditer(r"<item\b[^>]*>.*?</item>", original, re.DOTALL))
if len(item_matches) != len(orig_items):
    raise SystemExit("appcast.xml 的 <item> 结构与 XML 解析结果不一致。")

match = item_matches[target_idx]
item_text = match.group(0)

enc_match = re.search(r"<enclosure\b[^>]*>", item_text, re.DOTALL)
if enc_match is None:
    raise SystemExit("目标 <item> 中未找到 <enclosure>。")

enc_text = enc_match.group(0)
updated_enc, count = re.subn(
    r'(\burl\s*=\s*)(?:"[^"]*"|\'[^\']*\')',
    lambda m: f"{m.group(1)}{quoteattr(new_url)}",
    enc_text,
    count=1,
)
if count != 1:
    raise SystemExit("目标 <enclosure> 中未找到 url 属性。")

updated_item = item_text[: enc_match.start()] + updated_enc + item_text[enc_match.end() :]
updated = original[: match.start()] + updated_item + original[match.end() :]

new_root = ET.fromstring(updated)
new_items = new_root.findall("./channel/item")
if len(new_items) != len(orig_items):
    raise SystemExit("改写后 <item> 数量变化。")

for idx, (o_item, n_item) in enumerate(zip(orig_items, new_items)):
    o_enc = o_item.find("enclosure")
    n_enc = n_item.find("enclosure")
    if (o_enc is None) != (n_enc is None):
        raise SystemExit(f"第 {idx + 1} 个 <item> 的 <enclosure> 丢失。")
    if o_enc is None:
        continue
    for attr in (SPARKLE_ED_SIG, "length", "type"):
        if o_enc.attrib.get(attr) != n_enc.attrib.get(attr):
            raise SystemExit(f"第 {idx + 1} 个 <item> 的 <enclosure> 属性 {attr} 被意外修改。")
    if idx == target_idx:
        if n_enc.attrib.get("url") != new_url:
            raise SystemExit("改写后的 <enclosure url> 与预期不一致。")
    else:
        if n_enc.attrib.get("url") != o_enc.attrib.get("url"):
            raise SystemExit(f"非目标 <item> #{idx + 1} 的 <enclosure url> 被意外修改。")

with open(dst_path, "w", encoding="utf-8", newline="") as fh:
    fh.write(updated)
PY
fi

print_plan() {
    local order=$1 key=$2 file=$3 content_type=$4 cache_control=$5
    local size encoded_key target_url
    size=$(file_size_bytes "$file")
    encoded_key="$(encode_object_key "$key")"
    if [[ "$upload_mode" == "proxy" ]]; then
        target_url="${proxy_url}/${encoded_key}"
    else
        target_url="${api_base_url}/accounts/<account_id>/r2/buckets/${bucket}/objects/${encoded_key}"
    fi
    printf '[dry-run] #%d PUT %s | size=%s | Content-Type: %s | Cache-Control: %s | source=%s\n' \
        "$order" "$target_url" "$size" "$content_type" "$cache_control" "$file"
}

if [[ "$dry_run" == true ]]; then
    step=1
    print_plan "$step" "$dmg_key" "$dmg_path" "application/x-apple-diskimage" "$IMMUTABLE_CACHE_CONTROL"
    step=$((step + 1))
    print_plan "$step" "$sha256_key" "$upload_sha256_path" "text/plain; charset=utf-8" "$IMMUTABLE_CACHE_CONTROL"
    step=$((step + 1))
    if [[ -n "$upload_appcast_path" ]]; then
        print_plan "$step" "$appcast_key" "$upload_appcast_path" "application/xml; charset=utf-8" "$POINTER_CACHE_CONTROL"
        step=$((step + 1))
    else
        echo "[dry-run] 跳过 appcast.xml（未提供或已显式跳过）"
    fi
    if [[ "$skip_latest" == true ]]; then
        echo "[dry-run] 跳过 latest.json（--skip-latest）"
    else
        print_plan "$step" "$latest_key" "$latest_json_path" "application/json; charset=utf-8" "$POINTER_CACHE_CONTROL"
    fi
    exit 0
fi

auth_header_file="$tmp_dir/auth.header"
if [[ "$upload_mode" == "proxy" ]]; then
    printf 'Authorization: Bearer %s\n' "$upload_proxy_token" > "$auth_header_file"
    target_base_url="$proxy_url"
else
    printf 'Authorization: Bearer %s\n' "$api_token" > "$auth_header_file"
    target_base_url="$api_base_url"
fi
chmod 600 "$auth_header_file"

curl_proto_args=()
if [[ "$target_base_url" == https://* ]]; then
    curl_proto_args=(--proto '=https' --proto-redir '=https')
fi

r2_put_object() {
    local key=$1 file=$2 content_type=$3 cache_control=$4
    local encoded_key url expected_size resp_headers resp_body http_code
    local api_success="" proxy_ok="" result_key="" result_size="" etag="" size_verified=false
    local head_headers head_code head_length

    encoded_key="$(encode_object_key "$key")"
    if [[ "$upload_mode" == "proxy" ]]; then
        url="${proxy_url}/${encoded_key}"
    else
        url="${api_base_url}/accounts/${account_id}/r2/buckets/${bucket}/objects/${encoded_key}"
    fi
    expected_size=$(file_size_bytes "$file")
    (( expected_size <= MAX_R2_REST_BYTES )) || die "文件大小超过单文件上传限制（300 MiB）：key=${key} size=${expected_size}"
    resp_headers="$tmp_dir/resp.headers"
    resp_body="$tmp_dir/resp.body"

    http_code=$(curl -sS ${curl_proto_args[@]+"${curl_proto_args[@]}"} \
        --retry 3 --retry-delay 2 --max-time 600 \
        --upload-file "$file" \
        -H @"$auth_header_file" \
        -H "Expect:" \
        -H "Content-Type: $content_type" \
        -H "Cache-Control: $cache_control" \
        -D "$resp_headers" \
        -o "$resp_body" \
        -w '%{http_code}' \
        "$url")

    if [[ ! "$http_code" =~ ^2[0-9]{2}$ ]]; then
        echo "上传 R2 失败：key=${key} HTTP=${http_code}" >&2
        print_truncated_error_body "$resp_body"
        exit 1
    fi

    if [[ "$upload_mode" == "proxy" ]]; then
        if [[ ! -s "$resp_body" ]] || ! grep -q '^[[:space:]]*{' "$resp_body"; then
            echo "上传 R2 代理返回非 JSON 响应：key=${key} HTTP=${http_code}" >&2
            print_truncated_error_body "$resp_body"
            exit 1
        fi
        proxy_ok=$(jq -r 'if type == "object" and .ok == true then "true" else "" end' "$resp_body" 2>/dev/null || true)
        if [[ "$proxy_ok" != "true" ]]; then
            echo "上传 R2 代理返回失败：key=${key}" >&2
            print_truncated_error_body "$resp_body"
            exit 1
        fi
        result_key=$(jq -r '.key // empty' "$resp_body" 2>/dev/null || true)
        if [[ -n "$result_key" && "$result_key" != "$key" && "$result_key" != "$encoded_key" ]]; then
            die "上传 R2 代理返回键名不匹配：预期=${key} 返回=${result_key}"
        fi
        result_size=$(jq -r '.size // empty' "$resp_body" 2>/dev/null || true)
        if [[ -n "$result_size" && "$result_size" != "$expected_size" ]]; then
            die "上传 R2 代理返回大小不匹配：key=${key} 预期=${expected_size} 返回=${result_size}"
        fi
        etag=$(jq -r '.etag // empty' "$resp_body" 2>/dev/null || true)
        if [[ -z "$etag" && -f "$resp_headers" ]]; then
            etag=$(awk 'tolower($0) ~ /^etag:/ {val=$0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/\r$/, "", val)} END {if (val != "") print val}' "$resp_headers")
        fi
        echo "已上传 R2（代理模式）：${key} (${expected_size} bytes, HTTP ${http_code}${etag:+, ETag=${etag}})"
        return 0
    fi

    if [[ -s "$resp_body" ]] && grep -q '^[[:space:]]*{' "$resp_body"; then
        api_success=$(jq -r 'if has("success") then (.success | tostring) else "" end' "$resp_body" 2>/dev/null || true)
        if [[ -n "$api_success" && "$api_success" != "true" ]]; then
            echo "上传 R2 返回失败：key=${key}" >&2
            print_truncated_error_body "$resp_body"
            exit 1
        fi
        result_size=$(jq -r '.result.size // empty' "$resp_body" 2>/dev/null || true)
        if [[ "$result_size" =~ ^[0-9]+$ ]]; then
            if [[ "$result_size" != "$expected_size" ]]; then
                die "上传 R2 大小不匹配：key=${key} 预期=${expected_size} 返回=${result_size}"
            fi
            size_verified=true
        fi
        etag=$(jq -r '.result.etag // empty' "$resp_body" 2>/dev/null || true)
    fi

    if [[ -z "$etag" && -f "$resp_headers" ]]; then
        etag=$(awk 'tolower($0) ~ /^etag:/ {val=$0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/\r$/, "", val)} END {if (val != "") print val}' "$resp_headers")
    fi

    # 若 PUT 响应未带 ETag 且未返回 size，补充执行一次 HEAD 校验确保对象已落盘（仅直传模式）。
    if [[ -z "$etag" && "$size_verified" == false ]]; then
        head_headers="$tmp_dir/head.headers"
        head_code=$(curl -sS -I ${curl_proto_args[@]+"${curl_proto_args[@]}"} \
            --max-time 60 \
            -H @"$auth_header_file" \
            -D "$head_headers" \
            -o /dev/null \
            -w '%{http_code}' \
            "$url")
        if [[ "$head_code" =~ ^2[0-9]{2}$ ]]; then
            head_length=$(awk 'tolower($0) ~ /^content-length:/ {val=$0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/\r$/, "", val)} END {if (val != "") print val}' "$head_headers")
            if [[ "$head_length" =~ ^[0-9]+$ && "$head_length" != "$expected_size" ]]; then
                die "HEAD 校验大小不匹配：key=${key} 预期=${expected_size} 返回=${head_length}"
            fi
            etag=$(awk 'tolower($0) ~ /^etag:/ {val=$0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/\r$/, "", val)} END {if (val != "") print val}' "$head_headers")
        elif [[ "$head_code" == "405" && "$api_success" == "true" ]]; then
            echo "提示：R2 API 不支持 HEAD 校验，已依据 PUT success=true 继续：${key}"
        else
            die "HEAD 校验失败：key=${key} HTTP=${head_code}"
        fi
    fi

    echo "已上传 R2：${key} (${expected_size} bytes, HTTP ${http_code}${etag:+, ETag=${etag}})"
}

verify_base_url="$public_base_url"
if [[ -n "${MODA_R2_TEST_PUBLIC_BASE_URL:-}" ]]; then
    test_pub="${MODA_R2_TEST_PUBLIC_BASE_URL%/}"
    if is_loopback_test_enabled && is_proxy_loopback_url "$test_pub"; then
        verify_base_url="$test_pub"
    else
        die "无效的 MODA_R2_TEST_PUBLIC_BASE_URL（仅限测试回环且需开启 MODA_R2_TEST_ALLOW_LOOPBACK_API=1）。"
    fi
fi

public_curl_proto_args=()
if [[ "$verify_base_url" == https://* ]]; then
    public_curl_proto_args=(--proto '=https' --proto-redir '=https')
fi

ensure_immutable_absent() {
    local key=$1 encoded_key url status
    encoded_key="$(encode_object_key "$key")"
    url="${verify_base_url}/${encoded_key}"
    status=$(curl -sS -I ${public_curl_proto_args[@]+"${public_curl_proto_args[@]}"} \
        --connect-timeout 15 --max-time 30 \
        -o /dev/null -w '%{http_code}' "$url") || die "检查不可变对象是否存在失败：${url}"
    case "$status" in
        404) return 0 ;;
        200|206|304) die "拒绝覆盖已存在的不可变 R2 对象 ${key}（${url} 返回 HTTP ${status}）。" ;;
        *) die "检查不可变 R2 对象 ${key} 时返回异常 HTTP ${status}（${url}）。" ;;
    esac
}

verify_public_resource() {
    local label=$1 method=$2 key=$3 check_fn=$4
    local encoded_key url out_file attempt status last_reason="unknown"
    encoded_key="$(encode_object_key "$key")"
    url="${verify_base_url}/${encoded_key}"
    out_file="$tmp_dir/pub-verify-${label}"
    for ((attempt = 1; attempt <= verify_attempts; attempt++)); do
        local curl_method_args=()
        [[ "$method" == "HEAD" ]] && curl_method_args=(-I)
        if status=$(curl -sS ${curl_method_args[@]+"${curl_method_args[@]}"} \
            ${public_curl_proto_args[@]+"${public_curl_proto_args[@]}"} \
            --connect-timeout 15 --max-time 30 \
            -o "$out_file" -w '%{http_code}' "$url"); then
            if [[ "$status" == "200" ]]; then
                if "$check_fn" "$out_file"; then
                    echo "公网校验通过（${label}）：${url} (HTTP 200)"
                    return 0
                fi
                last_reason="内容校验不匹配"
            else
                last_reason="HTTP ${status}"
            fi
        else
            last_reason="curl 请求失败"
        fi
        if (( attempt < verify_attempts && verify_delay > 0 )); then sleep "$verify_delay"; fi
    done
    die "公网校验 ${label} 失败（${url}，尝试 ${verify_attempts} 次）：${last_reason}"
}

check_pub_dmg() {
    local cl
    cl=$(awk 'tolower($1)=="content-length:" {gsub("\r", "", $2); val=$2} END {print val}' "$1")
    [[ "$cl" == "$dmg_size" ]]
}

check_pub_sha256() {
    [[ "$(tr -d '\r' < "$1" | awk 'NR==1 {print; exit}')" == "${dmg_sha256}  ${dmg_filename}" ]]
}

check_pub_appcast() {
    python3 - "$1" "$public_dmg_url" <<'PY'
import sys, xml.etree.ElementTree as ET
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
root = ET.parse(sys.argv[1]).getroot()
for item in root.findall("./channel/item"):
    enc = item.find("enclosure")
    if enc is not None and enc.attrib.get("url") == sys.argv[2] and enc.attrib.get(f"{{{NS}}}edSignature"):
        raise SystemExit(0)
raise SystemExit(1)
PY
}

check_pub_latest() {
    jq -e --arg app "$slug" --arg tag "$tag" --arg sha256 "$dmg_sha256" --arg url "$public_dmg_url" \
        '.app == $app and .tag == $tag and .sha256 == $sha256 and .url == $url' "$1" >/dev/null 2>&1
}

if [[ "$no_overwrite_immutable" == true ]]; then
    ensure_immutable_absent "$dmg_key"
    ensure_immutable_absent "$sha256_key"
fi

# 严格原子顺序：先上传不可变版本化产物，再上传 appcast.xml，最后上传 latest.json，确保消费端读取 latest.json 时前序产物均已落盘。
r2_put_object "$dmg_key" "$dmg_path" "application/x-apple-diskimage" "$IMMUTABLE_CACHE_CONTROL"
r2_put_object "$sha256_key" "$upload_sha256_path" "text/plain; charset=utf-8" "$IMMUTABLE_CACHE_CONTROL"

if [[ "$verify_public" == true ]]; then
    verify_public_resource "dmg" "HEAD" "$dmg_key" check_pub_dmg
    verify_public_resource "sha256" "GET" "$sha256_key" check_pub_sha256
fi

if [[ -n "$upload_appcast_path" ]]; then
    r2_put_object "$appcast_key" "$upload_appcast_path" "application/xml; charset=utf-8" "$POINTER_CACHE_CONTROL"
    if [[ "$verify_public" == true ]]; then
        verify_public_resource "appcast" "GET" "$appcast_key" check_pub_appcast
    fi
else
    echo "跳过 appcast.xml（本次发版未生成或已跳过）。"
fi

if [[ "$skip_latest" == true ]]; then
    echo "跳过 latest.json（--skip-latest）。"
else
    r2_put_object "$latest_key" "$latest_json_path" "application/json; charset=utf-8" "$POINTER_CACHE_CONTROL"
    if [[ "$verify_public" == true ]]; then
        verify_public_resource "latest" "GET" "$latest_key" check_pub_latest
    fi
fi
echo "R2 发布同步完成：${public_dmg_url}"
