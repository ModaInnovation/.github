#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

usage() {
    cat <<'EOF'
用法: appcast.sh [选项]

选项:
  --r2-only               R2-only / 私有仓模式：仅生成指向 R2 enclosure 的 appcast.xml（严禁 GitHub URL）
  --dmg <path>            可选：显式指定 DMG 路径（默认 $MODA_OUTPUT_DIR/<AppName>-<version>-arm64.dmg）
  --dmg-name <filename>   可选：覆盖输出目录中的 DMG 文件名
  --tag <tag>             可选：覆盖 R2 路径中的版本标签（默认 v<CFBundleShortVersionString>）
  --key <path>            可选：覆盖 Sparkle Ed25519 私钥路径（默认 $MODA_SIGNING_DIR/sparkle.ed25519）
  --sparkle-dir <path>         可选：已校验解压的 Sparkle 目录（未指定时自动调用 sparkle.sh）
  --release-notes-html <path>  可选：安全 HTML 发布说明片段，写入 <item><description> CDATA（默认 $MODA_RELEASE_NOTES_HTML_FILE）
  --output <path>              可选：--r2-only 模式下指定 appcast 输出路径（默认 $MODA_OUTPUT_DIR/appcast.xml）
  -h, --help              显示帮助
EOF
}

r2_only=false
if [[ "${MODA_R2_ONLY:-}" == "1" || "${MODA_R2_ONLY:-}" == "true" ]]; then
    r2_only=true
fi
dmg_override="${MODA_DMG_PATH:-}"
dmg_name="${MODA_DMG_NAME:-}"
release_tag="${MODA_RELEASE_TAG:-}"
key="${MODA_SPARKLE_PRIVATE_KEY_FILE:-$MODA_SIGNING_DIR/sparkle.ed25519}"
sparkle_dir=""
release_notes_html="${MODA_RELEASE_NOTES_HTML_FILE:-}"
r2_output_path=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --r2-only) r2_only=true; shift ;;
        --dmg) dmg_override=${2:?缺少 --dmg 参数}; shift 2 ;;
        --dmg-name) dmg_name=${2:?缺少 --dmg-name 参数}; shift 2 ;;
        --tag) release_tag=${2:?缺少 --tag 参数}; shift 2 ;;
        --key) key=${2:?缺少 --key 参数}; shift 2 ;;
        --sparkle-dir) sparkle_dir=${2:?缺少 --sparkle-dir 参数}; shift 2 ;;
        --release-notes-html) release_notes_html=${2:?缺少 --release-notes-html 参数}; shift 2 ;;
        --output) r2_output_path=${2:?缺少 --output 参数}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 1 ;;
    esac
done

if [[ -n "$release_notes_html" ]]; then
    [[ -f "$release_notes_html" ]] || { echo "未找到发布说明 HTML 文件：$release_notes_html" >&2; exit 1; }
    command -v python3 >/dev/null 2>&1 || { echo "处理发布说明 HTML 需要 python3。" >&2; exit 1; }
fi

output_dir="$MODA_OUTPUT_DIR"
version=$(plutil -extract CFBundleShortVersionString raw "$MODA_INFO_PLIST")
tag="${release_tag:-v${version}}"
if [[ "$tag" == *"/"* || "$tag" == *".."* || "$tag" =~ [[:space:]] ]]; then
    echo "无效的发布标签：$tag" >&2
    exit 1
fi
if [[ -n "$dmg_override" ]]; then
    dmg="$dmg_override"
    name=$(basename "$dmg")
else
    name="${dmg_name:-${MODA_APP_NAME}-${version}-arm64.dmg}"
    dmg="$output_dir/$name"
fi
[[ -f "$key" && -f "$dmg" ]] || { echo "请检查更新签名密钥和安装包。" >&2; exit 1; }

work_dir=$(mktemp -d)
owned_sparkle=""
mount="$work_dir/volume"
cleanup() {
    if [[ -d "$mount/${MODA_APP_NAME}.app" ]]; then hdiutil detach -quiet "$mount" || return; fi
    rm -rf -- "$work_dir"
    if [[ -n "$owned_sparkle" ]]; then
        rm -rf -- "$owned_sparkle"
    fi
}
trap cleanup EXIT

if [[ -n "$sparkle_dir" ]]; then
    sparkle="$sparkle_dir"
else
    sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
    owned_sparkle="$sparkle"
fi

hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$dmg"
app="$mount/${MODA_APP_NAME}.app"
codesign --verify --strict --deep "$app"
plist="$app/Contents/Info.plist"
for field in CFBundleVersion CFBundleShortVersionString CFBundleIdentifier SUPublicEDKey SUFeedURL; do
    [[ $(plutil -extract "$field" raw "$plist") == $(plutil -extract "$field" raw "$MODA_INFO_PLIST") ]] || exit 1
done
build=$(plutil -extract CFBundleVersion raw "$plist")
minimum=$(plutil -extract LSMinimumSystemVersion raw "$plist")
identifier=$(plutil -extract CFBundleIdentifier raw "$plist")
feed=$(plutil -extract SUFeedURL raw "$plist")
public_key=$(plutil -extract SUPublicEDKey raw "$plist")
hdiutil detach -quiet "$mount"

# 校验公私钥配对，避免发出旧版本无法验证的更新。
swift -e 'import Foundation
import CryptoKit
let rawText = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let seed = Data(base64Encoded: rawText), seed.count == 32 else { exit(1) }
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
guard key.publicKey.rawRepresentation.base64EncodedString() == CommandLine.arguments[2] else { exit(1) }' "$key" "$public_key"

r2_base="${MODA_R2_PUBLIC_BASE_URL:-${R2_PUBLIC_BASE_URL:-https://dl.modainnovation.com}}"
r2_base="${r2_base%/}"
if [[ ! "$r2_base" =~ ^https://[^[:space:]]+$ ]]; then
    echo "无效的 R2 公网基址（必须以 https:// 开头）：$r2_base" >&2
    exit 1
fi
r2_slug="${MODA_R2_APP_SLUG:-${R2_APP_SLUG:-}}"
if [[ -z "$r2_slug" ]]; then
    repo_source="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
    if [[ -n "$repo_source" ]]; then
        r2_slug="${repo_source#*/}"
    else
        r2_slug="$MODA_APP_SLUG"
    fi
fi
r2_slug=$(printf '%s' "$r2_slug" | tr '[:upper:]' '[:lower:]')
if [[ ! "$r2_slug" =~ ^[a-z0-9][a-z0-9._-]*$ || "$r2_slug" == *".."* ]]; then
    echo "无效的 R2 应用 slug：$r2_slug" >&2
    exit 1
fi
encoded_name=$(jq -rn --arg s "$name" '$s | @uri')
r2_url="${r2_base}/${r2_slug}/${tag}/${encoded_name}"

if [[ "$r2_only" == true ]]; then
    python3 - "$feed" "$r2_url" <<'PY'
import re, sys
from urllib.parse import urlsplit

GITHUB_DOMAINS = ("github.com", "githubusercontent.com", "github.io", "githubassets.com", "github.dev", "githubapp.com")
HOST_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")

def assert_non_github_https(label: str, url: str) -> None:
    if any(ch.isspace() or ord(ch) < 0x20 for ch in url):
        raise SystemExit(f"R2-only 模式拒绝含空白或控制字符的 {label}：{url!r}")
    parts = urlsplit(url)
    host = (parts.hostname or "").lower().rstrip(".")
    if parts.scheme.lower() != "https" or parts.username is not None or parts.password is not None or "@" in parts.netloc:
        raise SystemExit(f"R2-only 模式要求 {label} 为无 userinfo 的合法 https:// URL：{url}")
    if not host or len(host) > 253 or not HOST_RE.fullmatch(host):
        raise SystemExit(f"R2-only 模式要求 {label} 为合法多段域名：{url}")
    if host in GITHUB_DOMAINS or any(host.endswith("." + d) for d in GITHUB_DOMAINS):
        raise SystemExit(f"R2-only / 私有仓模式严禁 {label} 指向 GitHub（{host}）：{url}")

assert_non_github_https("SUFeedURL", sys.argv[1])
assert_non_github_https("R2 enclosure URL", sys.argv[2])
PY
fi

signer="$sparkle/bin/sign_update"
signature=$("$signer" -f "$key" -p "$dmg")
"$signer" --verify -f "$key" "$dmg" "$signature"
length=$(stat -f %z "$dmg")

description_fragment=""
if [[ -n "$release_notes_html" ]]; then
    description_fragment="$work_dir/description-fragment.xml"
    python3 - "$release_notes_html" "$description_fragment" <<'PY'
import re
import sys

src_path, dst_path = sys.argv[1:3]
with open(src_path, "rb") as fh:
    raw = fh.read().decode("utf-8", errors="replace")

text = raw.replace("\r\n", "\n").replace("\r", "\n")
text = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", text)
cleaned = "".join(
    ch
    for ch in text
    if not (
        (ord(ch) < 0x20 and ch not in ("\t", "\n"))
        or ord(ch) == 0x7F
        or ord(ch) in (0xFFFE, 0xFFFF)
        or 0xD800 <= ord(ch) <= 0xDFFF
    )
).strip()

upper = cleaned.upper()
if "<!DOCTYPE" in upper or "<!ENTITY" in upper:
    raise SystemExit("发布说明 HTML 拒绝包含 <!DOCTYPE 或 <!ENTITY 声明。")

if cleaned:
    safe_cdata = cleaned.replace("]]>", "]]]]><![CDATA[>")
    with open(dst_path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f"      <description><![CDATA[{safe_cdata}]]></description>\n")
else:
    open(dst_path, "w", encoding="utf-8").close()
PY
fi

write_and_sign_appcast() {
    local enclosure_url=$1 xml_path=$2 dest_path=$3
    {
        cat <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>${MODA_APP_NAME}</title>
    <sparkle:bundleIdentifier>$identifier</sparkle:bundleIdentifier>
    <item>
      <title>${MODA_APP_NAME} $version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
XML
        if [[ -n "$description_fragment" && -s "$description_fragment" ]]; then
            cat "$description_fragment"
        fi
        cat <<XML
      <enclosure url="$enclosure_url" length="$length" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
    } > "$xml_path"
    xmllint --nonet --noout "$xml_path"
    "$signer" -f "$key" "$xml_path"
    "$signer" --verify -f "$key" "$xml_path"
    mkdir -p "$(dirname "$dest_path")"
    mv "$xml_path" "$dest_path"
}

if [[ "$r2_only" == true ]]; then
    dest="${r2_output_path:-$output_dir/appcast.xml}"
    write_and_sign_appcast "$r2_url" "$work_dir/appcast-r2.xml" "$dest"
    echo "$dest"
else
    url="${feed%/latest/download/appcast.xml}/download/${tag}/${encoded_name}"
    write_and_sign_appcast "$url" "$work_dir/appcast.xml" "$output_dir/appcast.xml"
    write_and_sign_appcast "$r2_url" "$work_dir/appcast-r2.xml" "$output_dir/appcast-r2.xml"
    echo "$output_dir/appcast.xml"
fi
