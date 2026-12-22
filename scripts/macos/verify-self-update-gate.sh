#!/bin/bash
set -euo pipefail
umask 077

# Moda Innovation macOS 自更新门禁脚本（PR / Release 模式）：
# 1. 校验 Info.plist 必填 Sparkle 键、类型与占位符拦截（R2-only / 私有仓模式严禁 GitHub 系域名）
# 2. Release 模式校验 SUPublicEDKey 与 SPARKLE_PRIVATE_KEY 派生公钥严格一致
# 3. 校验 CFBundleVersion 严格大于线上 appcast.xml 当前最高 sparkle:version（仅 404 + --allow-initial-release 放行；错误一律 fail-closed）

usage() {
    cat <<'EOF'
用法: verify-self-update-gate.sh [--mode pr|release] [--plist <path>] [--r2-only]
      [--expected-feed-url <url>] [--expected-tag <tag>] [--private-key-file <path>]
      [--remote-appcast-url <url>] [--check-remote-version] [--allow-initial-release]
EOF
}

die() { echo "错误：$*" >&2; exit 1; }
is_truthy() { [[ "${1:-}" == "1" || "${1:-}" == "true" ]]; }

mode="${MODA_GATE_MODE:-pr}"
plist_path="${MODA_INFO_PLIST:-Resources/Info.plist}"
disallow_github_feed=false
if is_truthy "${MODA_R2_ONLY:-}" || is_truthy "${MODA_DISALLOW_GITHUB_FEED:-}"; then disallow_github_feed=true; fi
expected_feed_url="${MODA_EXPECTED_FEED_URL:-}"
expected_tag=""
private_key_file="${SPARKLE_PRIVATE_KEY_FILE:-}"
remote_appcast_url=""
check_remote_version=false
allow_initial_release=false
if is_truthy "${MODA_ALLOW_INITIAL_RELEASE:-}"; then allow_initial_release=true; fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode) mode=${2:?缺少 --mode 参数}; shift 2 ;;
        --plist) plist_path=${2:?缺少 --plist 参数}; shift 2 ;;
        --r2-only|--disallow-github-feed) disallow_github_feed=true; shift ;;
        --expected-feed-url) expected_feed_url=${2:?缺少 --expected-feed-url 参数}; shift 2 ;;
        --expected-tag) expected_tag=${2:?缺少 --expected-tag 参数}; shift 2 ;;
        --private-key-file) private_key_file=${2:?缺少 --private-key-file 参数}; shift 2 ;;
        --remote-appcast-url) remote_appcast_url=${2:?缺少 --remote-appcast-url 参数}; shift 2 ;;
        --check-remote-version) check_remote_version=true; shift ;;
        --allow-initial-release) allow_initial_release=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

case "$mode" in
    pr) ;;
    release) check_remote_version=true ;;
    *) die "无效的 --mode：$mode（仅支持 pr 或 release）" ;;
esac

[[ -f "$plist_path" ]] || die "未找到 Info.plist：$plist_path"
command -v python3 >/dev/null 2>&1 || die "缺少 python3。"

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT

meta_file="$tmp_dir/plist-meta.tsv"
python3 - "$plist_path" "$disallow_github_feed" "$expected_feed_url" "$expected_tag" "$meta_file" <<'PY'
import base64, plistlib, re, sys
from urllib.parse import urlsplit

plist_path, disallow_gh_str, expected_feed, expected_tag, meta_out = sys.argv[1:6]
disallow_gh = disallow_gh_str == "true"
GITHUB_DOMAINS = ("github.com", "githubusercontent.com", "github.io", "githubassets.com", "github.dev", "githubapp.com")
HOST_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")
VER_RE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?")
errors = []

try:
    with open(plist_path, "rb") as fh:
        data = plistlib.load(fh)
except Exception as exc:
    raise SystemExit(f"错误：无法解析 Info.plist ({plist_path})：{exc}")
if not isinstance(data, dict):
    raise SystemExit(f"错误：Info.plist 根节点必须为 dict：{plist_path}")

def is_github_host(host: str) -> bool:
    return host in GITHUB_DOMAINS or any(host.endswith("." + d) for d in GITHUB_DOMAINS)

for k, v in data.items():
    if isinstance(v, str) and ("$(" in v or "${" in v):
        errors.append(f"Info.plist 键 {k} 包含未展开占位符（$( 或 ${{）：{v!r}")

bundle_id = data.get("CFBundleIdentifier")
if not isinstance(bundle_id, str) or not re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+", bundle_id):
    errors.append(f"CFBundleIdentifier 缺失或格式无效：{bundle_id!r}")

short_version = data.get("CFBundleShortVersionString")
if (
    not isinstance(short_version, str)
    or any(ch.isspace() or ord(ch) < 0x20 for ch in short_version)
    or ".." in short_version
    or not VER_RE.fullmatch(short_version)
):
    errors.append(f"CFBundleShortVersionString 缺失或格式无效（须为 X.Y.Z）：{short_version!r}")

bundle_version = data.get("CFBundleVersion")
if not isinstance(bundle_version, str) or not re.fullmatch(r"[1-9][0-9]*", bundle_version):
    errors.append(f"CFBundleVersion 必须为正整数字符串，实际：{bundle_version!r}")

if expected_tag:
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?", expected_tag) or ".." in expected_tag:
        errors.append(f"无效的发布标签格式：{expected_tag!r}")
    elif isinstance(short_version, str) and short_version != expected_tag[1:].split("-", 1)[0]:
        errors.append(f"CFBundleShortVersionString ({short_version}) 与标签 {expected_tag} 不一致")

feed_url = data.get("SUFeedURL")
if not isinstance(feed_url, str) or not feed_url:
    errors.append("缺少必填 Sparkle 键：SUFeedURL")
elif any(ch.isspace() or ord(ch) < 0x20 for ch in feed_url) or "$(" in feed_url or "${" in feed_url:
    errors.append(f"SUFeedURL 包含非法字符或未展开占位符：{feed_url!r}")
else:
    parts = urlsplit(feed_url)
    host = (parts.hostname or "").lower().rstrip(".")
    if parts.scheme.lower() != "https":
        errors.append(f"SUFeedURL 必须使用 https:// 协议：{feed_url}")
    if parts.username is not None or parts.password is not None or "@" in parts.netloc:
        errors.append(f"SUFeedURL 禁止包含 userinfo（@）：{feed_url}")
    if not host or len(host) > 253 or not HOST_RE.fullmatch(host):
        errors.append(f"SUFeedURL 主机名无效（需为合法多段域名）：{feed_url}")
    elif disallow_gh and is_github_host(host):
        errors.append(f"私有仓 / R2-only 模式严禁 SUFeedURL 指向 GitHub（{host}）：{feed_url}")
    if not parts.path or parts.path == "/":
        errors.append(f"SUFeedURL 缺少具体文件路径：{feed_url}")
    if expected_feed and feed_url != expected_feed:
        errors.append(f"SUFeedURL 与期望不一致：实际={feed_url}，期望={expected_feed}")

pub_key = data.get("SUPublicEDKey")
if not isinstance(pub_key, str) or not pub_key or any(ch.isspace() for ch in pub_key):
    errors.append("缺少或包含空白字符的 SUPublicEDKey")
else:
    try:
        if len(base64.b64decode(pub_key, validate=True)) != 32:
            errors.append("SUPublicEDKey 解码长度必须为 32 字节")
    except Exception:
        errors.append("SUPublicEDKey 不是合法的 Base64 编码")

for key, expected_val in (
    ("SURequireSignedFeed", True),
    ("SURequireFeedBundleIdentifier", True),
    ("SUVerifyUpdateBeforeExtraction", True),
    ("SUEnableAutomaticChecks", True),
    ("SUAllowsAutomaticUpdates", False),
    ("SUEnableSystemProfiling", False),
):
    if key not in data or type(data[key]) is not bool or data[key] is not expected_val:
        errors.append(f"Sparkle 键 {key} 缺失或非布尔值 {str(expected_val).lower()}（实际：{data.get(key)!r}）")

interval = data.get("SUScheduledCheckInterval")
if "SUScheduledCheckInterval" not in data or type(interval) is not int or interval <= 0:
    errors.append(f"Sparkle 键 SUScheduledCheckInterval 缺失或非正整数（实际：{interval!r}）")

if errors:
    for err in errors:
        sys.stderr.write(f"门禁失败：{err}\n")
    raise SystemExit(1)

with open(meta_out, "w", encoding="utf-8") as fh:
    fh.write(f"{bundle_id}\t{bundle_version}\t{feed_url}\t{pub_key}\n")
PY

IFS=$'\t' read -r bundle_id bundle_version feed_url public_ed_key < "$meta_file"
echo "Info.plist Sparkle 必填键校验通过（bundle=${bundle_id}, CFBundleVersion=${bundle_version}, SUFeedURL=${feed_url}）。"

if [[ "$mode" == "release" ]]; then
    resolved_key_file=""
    if [[ -n "$private_key_file" ]]; then
        [[ -s "$private_key_file" ]] || die "指定的 SPARKLE 私钥文件不存在或为空：$private_key_file"
        resolved_key_file="$private_key_file"
    elif [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
        resolved_key_file="$tmp_dir/sparkle.ed25519"
        printf '%s' "$SPARKLE_PRIVATE_KEY" > "$resolved_key_file"
        chmod 600 "$resolved_key_file"
    elif [[ -n "${MODA_SIGNING_DIR:-}" && -s "${MODA_SIGNING_DIR}/sparkle.ed25519" ]]; then
        resolved_key_file="${MODA_SIGNING_DIR}/sparkle.ed25519"
    else
        die "Release 模式缺少 SPARKLE_PRIVATE_KEY（或 --private-key-file）。"
    fi

    command -v swift >/dev/null 2>&1 || die "Release 模式公钥派生校验需要 swift（CryptoKit）。"
    swift -e 'import Foundation; import CryptoKit
let raw = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
guard let seed = Data(base64Encoded: raw), seed.count == 32 else {
    fputs("门禁失败：SPARKLE_PRIVATE_KEY 须为 32 字节 Base64 Ed25519 私钥种子。\n", stderr); exit(1)
}
let derived = try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation.base64EncodedString()
guard derived == CommandLine.arguments[2] else {
    fputs("门禁失败：SUPublicEDKey 与 SPARKLE_PRIVATE_KEY 派生公钥不一致。\n", stderr); exit(1)
}' "$resolved_key_file" "$public_ed_key"
    echo "Release 模式 Ed25519 公私钥配对校验通过。"
fi

validate_remote_url() {
    local label=$1 url=$2 allow_lb=$3 disallow_gh=$4
    python3 - "$label" "$url" "$allow_lb" "$disallow_gh" <<'PY'
import re, sys
from urllib.parse import urlsplit

label, url, allow_lb_str, disallow_gh_str = sys.argv[1:5]
allow_lb = allow_lb_str == "true"
disallow_gh = disallow_gh_str == "true"
GITHUB_DOMAINS = ("github.com", "githubusercontent.com", "github.io", "githubassets.com", "github.dev", "githubapp.com")
HOST_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")

if not url or any(ch.isspace() or ord(ch) < 0x20 for ch in url) or "$(" in url or "${" in url:
    raise SystemExit(f"门禁失败：{label} 包含非法空白、控制字符或占位符：{url!r}")
parts = urlsplit(url)
if parts.username is not None or parts.password is not None or "@" in parts.netloc:
    raise SystemExit(f"门禁失败：{label} 禁止包含 userinfo（@）：{url}")
scheme = parts.scheme.lower()
host = (parts.hostname or "").lower().rstrip(".")
if scheme == "http" and allow_lb and re.fullmatch(r"127\.0\.0\.1:[0-9]+", parts.netloc) and parts.path.startswith("/"):
    raise SystemExit(0)
if scheme != "https":
    raise SystemExit(f"门禁失败：{label} 必须使用 https:// 协议：{url}")
if not host or len(host) > 253 or not HOST_RE.fullmatch(host):
    raise SystemExit(f"门禁失败：{label} 主机名无效：{url}")
if disallow_gh and (host in GITHUB_DOMAINS or any(host.endswith("." + d) for d in GITHUB_DOMAINS)):
    raise SystemExit(f"门禁失败：R2-only 模式严禁 {label} 指向 GitHub（{host}）：{url}")
if not parts.path or parts.path == "/":
    raise SystemExit(f"门禁失败：{label} 缺少具体路径：{url}")
PY
}

if [[ "$check_remote_version" == true ]]; then
    command -v curl >/dev/null 2>&1 || die "远端 appcast.xml 校验需要 curl。"
    target_remote_url="${remote_appcast_url:-$feed_url}"
    allow_loopback=false
    if is_truthy "${MODA_TEST_ALLOW_LOOPBACK_URL:-}" || is_truthy "${MODA_R2_TEST_ALLOW_LOOPBACK_API:-}"; then allow_loopback=true; fi

    validate_remote_url "远端 appcast URL" "$target_remote_url" "$allow_loopback" "$disallow_github_feed"

    remote_xml="$tmp_dir/remote-appcast.xml"
    curl_rc=0
    if [[ "$target_remote_url" == https://* ]]; then
        curl_meta=$(curl -sSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 30 -o "$remote_xml" -w '%{http_code}\t%{url_effective}' "$target_remote_url") || curl_rc=$?
    else
        curl_meta=$(curl -sS --connect-timeout 15 --max-time 30 -o "$remote_xml" -w '%{http_code}\t%{url_effective}' "$target_remote_url") || curl_rc=$?
    fi
    (( curl_rc == 0 )) || die "拉取远端 appcast.xml 失败（curl 退出码 ${curl_rc}，fail-closed）：${target_remote_url}"

    IFS=$'\t' read -r http_code effective_url <<< "$curl_meta"
    effective_allow_lb=false
    if [[ "$allow_loopback" == true && "$target_remote_url" == http://127.0.0.1:* ]]; then
        effective_allow_lb=true
    fi
    if [[ "$disallow_github_feed" == true ]]; then
        validate_remote_url "远端 appcast 重定向最终落点" "${effective_url:-}" "$effective_allow_lb" "true"
    fi

    if [[ "$http_code" == "404" ]]; then
        if [[ "$allow_initial_release" == true ]]; then
            echo "远端 appcast.xml 返回 HTTP 404，已显式允许首次初始化放行（CFBundleVersion=${bundle_version}）。"
            exit 0
        fi
        die "远端 appcast.xml 返回 HTTP 404（${target_remote_url}），未开启 --allow-initial-release，拒绝放行。"
    fi
    [[ "$http_code" == "200" ]] || die "远端 appcast.xml 返回异常 HTTP ${http_code}（fail-closed）：${target_remote_url}"

    python3 - "$remote_xml" "$bundle_id" "$bundle_version" "$target_remote_url" <<'PY'
import re, sys, xml.etree.ElementTree as ET

xml_path, expected_bundle_id, local_ver_str, remote_url = sys.argv[1:5]
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VER_TAG, BID_TAG = f"{{{NS}}}version", f"{{{NS}}}bundleIdentifier"

try:
    raw = open(xml_path, "r", encoding="utf-8").read()
except UnicodeDecodeError as exc:
    raise SystemExit(f"门禁失败：远端 appcast.xml 非合法 UTF-8 编码（{remote_url}）：{exc}")

if not raw.strip():
    raise SystemExit(f"门禁失败：远端 appcast.xml 内容为空（{remote_url}）。")
try:
    root = ET.fromstring(raw)
except ET.ParseError as exc:
    raise SystemExit(f"门禁失败：远端 appcast.xml 畸形无法解析（{remote_url}）：{exc}")

channel = root.find("channel")
if channel is None:
    raise SystemExit(f"门禁失败：远端 appcast.xml 缺少 <channel>（{remote_url}）。")
remote_bundle = (channel.findtext(BID_TAG) or "").strip()
if not remote_bundle:
    raise SystemExit(f"门禁失败：远端 appcast.xml 缺少 <sparkle:bundleIdentifier>（{remote_url}）。")
if remote_bundle != expected_bundle_id:
    raise SystemExit(f"门禁失败：远端 bundleIdentifier ({remote_bundle}) 与应用 ({expected_bundle_id}) 不匹配。")

items = channel.findall("item")
if not items:
    raise SystemExit(f"门禁失败：远端 appcast.xml 无任何 <item>（{remote_url}）。")

versions = []
for idx, item in enumerate(items, 1):
    elem_v = (item.findtext(VER_TAG) or "").strip()
    enc = item.find("enclosure")
    attr_v = (enc.attrib.get(VER_TAG) or "").strip() if enc is not None else ""
    if elem_v and attr_v and elem_v != attr_v:
        raise SystemExit(f"门禁失败：远端第 {idx} 个 <item> 的 sparkle:version 冲突。")
    ver = elem_v or attr_v
    if not re.fullmatch(r"[1-9][0-9]*", ver):
        raise SystemExit(f"门禁失败：远端第 {idx} 个 <item> 缺少正整数 sparkle:version（实际={ver!r}）。")
    versions.append(int(ver))

max_remote, local_ver = max(versions), int(local_ver_str)
if local_ver <= max_remote:
    raise SystemExit(f"门禁失败：本地 CFBundleVersion ({local_ver}) 必须严格大于线上最高 sparkle:version ({max_remote})。")
print(f"远端 appcast.xml 版本递增校验通过（本地 CFBundleVersion={local_ver} > 线上最高 sparkle:version={max_remote}）。")
PY
fi

echo "自更新门禁全部通过（mode=${mode}）。"
